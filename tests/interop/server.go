package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"sync/atomic"
	"time"
)

var expectedProto = []byte{0x08, 0x11, 0x1a, 0x03, 'A', 'd', 'a'}

func readGrpcFrame(r io.Reader) ([]byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	if hdr[0] != 0 {
		return nil, fmt.Errorf("compressed frame not supported")
	}
	n := binary.BigEndian.Uint32(hdr[1:5])
	if n > 1<<20 {
		return nil, fmt.Errorf("frame too large: %d", n)
	}
	payload := make([]byte, n)
	if _, err := io.ReadFull(r, payload); err != nil {
		return nil, err
	}
	return payload, nil
}

func writeGrpcFrame(w io.Writer, payload []byte) error {
	var hdr [5]byte
	hdr[0] = 0
	binary.BigEndian.PutUint32(hdr[1:5], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

// Encode User { int64 id = 1; string name = 3; }
func encodeUser(id uint64, name string) []byte {
	var out []byte
	if id != 0 {
		out = append(out, 0x08)
		out = binary.AppendUvarint(out, id)
	}
	if len(name) > 0 {
		out = append(out, 0x1a)
		out = binary.AppendUvarint(out, uint64(len(name)))
		out = append(out, name...)
	}
	return out
}

// Decode id (field 1 varint) from User protobuf.
func decodeUserID(b []byte) (uint64, error) {
	i := 0
	var id uint64
	for i < len(b) {
		tag, n := binary.Uvarint(b[i:])
		if n <= 0 {
			return 0, fmt.Errorf("bad tag")
		}
		i += n
		field := tag >> 3
		wire := tag & 7
		switch wire {
		case 0:
			v, m := binary.Uvarint(b[i:])
			if m <= 0 {
				return 0, fmt.Errorf("bad varint")
			}
			i += m
			if field == 1 {
				id = v
			}
		case 2:
			l, m := binary.Uvarint(b[i:])
			if m <= 0 || i+m+int(l) > len(b) {
				return 0, fmt.Errorf("bad bytes")
			}
			i += m + int(l)
		default:
			return 0, fmt.Errorf("unexpected wire type %d", wire)
		}
	}
	return id, nil
}

func main() {
	if len(os.Args) != 2 {
		os.Exit(2)
	}
	cert, err := makeCertificate(os.Args[1])
	if err != nil {
		_, _ = os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(1)
	}
	var cancelledStreams atomic.Int64
	mux := http.NewServeMux()
	mux.HandleFunc("POST /sample.UserService/Get", func(w http.ResponseWriter, r *http.Request) {
		request, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if r.ProtoMajor != 2 || r.Header.Get("Content-Type") != "application/grpc" ||
			r.Header.Get("Te") != "trailers" || r.Header.Get("X-Request-Id") != "rpc-1" ||
			r.Header.Get("Grpc-Timeout") == "" || err != nil || len(request) != 12 ||
			request[0] != 0 || int(binary.BigEndian.Uint32(request[1:5])) != len(request)-5 {
			http.Error(w, "invalid unary gRPC request", http.StatusBadRequest)
			return
		}
		for i, b := range expectedProto {
			if request[i+5] != b {
				http.Error(w, "unexpected protobuf bytes", http.StatusBadRequest)
				return
			}
		}
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message, x-server")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(request)
		w.Header().Set("grpc-status", "0")
		w.Header().Set("grpc-message", "interop%20ok")
		w.Header().Set("x-server", "go-tls-http2")
	})

	// Server-streaming: 1 request -> 3 flushed User responses + trailers.
	mux.HandleFunc("POST /sample.UserService/List", func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 || r.Header.Get("Content-Type") != "application/grpc" ||
			r.Header.Get("Te") != "trailers" || r.Header.Get("Grpc-Timeout") == "" {
			http.Error(w, "invalid server-stream request", http.StatusBadRequest)
			return
		}
		payload, err := readGrpcFrame(r.Body)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		baseID, err := decodeUserID(payload)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		flusher, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message, x-stream")
		w.WriteHeader(http.StatusOK)
		for i := uint64(1); i <= 3; i++ {
			msg := encodeUser(baseID+i, fmt.Sprintf("Ada-%d", i))
			if err := writeGrpcFrame(w, msg); err != nil {
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
		w.Header().Set("grpc-status", "0")
		w.Header().Set("grpc-message", "list%20ok")
		w.Header().Set("x-stream", "server")
	})

	// Client-streaming: N requests -> 1 summary User response after EOF.
	mux.HandleFunc("POST /sample.UserService/Upload", func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 || r.Header.Get("Content-Type") != "application/grpc" ||
			r.Header.Get("Te") != "trailers" {
			http.Error(w, "invalid client-stream request", http.StatusBadRequest)
			return
		}
		var sum uint64
		var count int
		for {
			payload, err := readGrpcFrame(r.Body)
			if err == io.EOF {
				break
			}
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			id, err := decodeUserID(payload)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			sum += id
			count++
		}
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message")
		w.WriteHeader(http.StatusOK)
		_ = writeGrpcFrame(w, encodeUser(sum, fmt.Sprintf("uploaded-%d", count)))
		w.Header().Set("grpc-status", "0")
		w.Header().Set("grpc-message", "upload%20ok")
	})

	// Bidirectional-streaming: echo each message immediately before client EOF.
	mux.HandleFunc("POST /sample.UserService/Chat", func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 || r.Header.Get("Content-Type") != "application/grpc" ||
			r.Header.Get("Te") != "trailers" {
			http.Error(w, "invalid bidi request", http.StatusBadRequest)
			return
		}
		flusher, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message")
		w.WriteHeader(http.StatusOK)
		if flusher != nil {
			flusher.Flush()
		}
		for {
			payload, err := readGrpcFrame(r.Body)
			if err == io.EOF {
				break
			}
			if err != nil {
				return
			}
			if err := writeGrpcFrame(w, payload); err != nil {
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
		w.Header().Set("grpc-status", "0")
		w.Header().Set("grpc-message", "chat%20ok")
	})

	// Deadline test: sleeps longer than client's grpc-timeout unless cancelled.
	mux.HandleFunc("POST /sample.UserService/Slow", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Grpc-Timeout") == "" {
			http.Error(w, "missing grpc-timeout", http.StatusBadRequest)
			return
		}
		flusher, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message")
		w.WriteHeader(http.StatusOK)
		if flusher != nil {
			flusher.Flush()
		}
		select {
		case <-time.After(400 * time.Millisecond):
			w.Header().Set("grpc-status", "0")
		case <-r.Context().Done():
		}
	})

	// Cancellation test: streams frames until client sends RST_STREAM(CANCEL).
	mux.HandleFunc("POST /sample.UserService/Infinite", func(w http.ResponseWriter, r *http.Request) {
		_, _ = readGrpcFrame(r.Body)
		flusher, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message")
		w.WriteHeader(http.StatusOK)
		if flusher != nil {
			flusher.Flush()
		}
		for i := uint64(1); i <= 1000; i++ {
			select {
			case <-r.Context().Done():
				cancelledStreams.Add(1)
				return
			default:
			}
			if err := writeGrpcFrame(w, encodeUser(i, fmt.Sprintf("tick-%d", i))); err != nil {
				cancelledStreams.Add(1)
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
			select {
			case <-r.Context().Done():
				cancelledStreams.Add(1)
				return
			case <-time.After(15 * time.Millisecond):
			}
		}
	})

	// Reports how many Infinite streams observed RST_STREAM cancellation.
	mux.HandleFunc("POST /sample.UserService/CancelCount", func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.ReadAll(io.LimitReader(r.Body, 1<<16))
		w.Header().Set("Content-Type", "application/grpc+proto")
		w.Header().Set("Trailer", "grpc-status, grpc-message")
		w.WriteHeader(http.StatusOK)
		_ = writeGrpcFrame(w, encodeUser(uint64(cancelledStreams.Load()), "cancelled"))
		w.Header().Set("grpc-status", "0")
		w.Header().Set("grpc-message", "ok")
	})

	server := &http.Server{
		Addr:      "127.0.0.1:18443",
		Handler:   mux,
		ErrorLog:  log.New(io.Discard, "", 0),
		TLSConfig: &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12, NextProtos: []string{"h2", "http/1.1"}},
	}
	listener, err := net.Listen("tcp", server.Addr)
	if err != nil {
		_, _ = os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(1)
	}
	if err := server.ServeTLS(listener, "", ""); err != nil && err != http.ErrServerClosed {
		_, _ = os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(1)
	}
}

func makeCertificate(path string) (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "localhost"},
		NotBefore:    now.Add(-time.Minute),
		NotAfter:     now.Add(time.Hour),
		DNSNames:     []string{"localhost"},
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600); err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: template}, nil
}
