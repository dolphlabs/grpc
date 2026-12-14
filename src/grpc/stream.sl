// Streaming gRPC over HTTP/2: server-streaming, client-streaming, and
// bidirectional-streaming for both clients and servers, with grpc-timeout
// deadline propagation and RST_STREAM cancellation.

import "encoding";
import "http2";
import "strings";
import "time";

// ---- Incremental 5-byte gRPC envelope decoder ----

pub gc struct GrpcFrameDecoder {
    buf: bytes,
    off: int,
    limits: GrpcLimits,
}

pub fn grpc_frame_decoder(limits: GrpcLimits) -> GrpcFrameDecoder {
    return GrpcFrameDecoder { buf: b"", off: 0, limits: limits };
}

pub fn grpc_decoder_feed(d: GrpcFrameDecoder, chunk: bytes) {
    if len(chunk) == 0 {
        return;
    }
    if d.off == len(d.buf) {
        d.buf = chunk;
        d.off = 0;
        return;
    }
    if d.off > 0 {
        d.buf = d.buf[d.off..len(d.buf)] + chunk;
        d.off = 0;
        return;
    }
    d.buf = d.buf + chunk;
}

pub fn grpc_decoder_has_trailing_bytes(d: GrpcFrameDecoder) -> bool {
    return d.off < len(d.buf);
}

pub fn grpc_decoder_next(d: GrpcFrameDecoder) -> result[opt[GrpcMessage], str] {
    let no_msg: opt[GrpcMessage] = none;
    let avail = len(d.buf) - d.off;
    if avail < 5 {
        return ok(no_msg);
    }
    if d.limits.max_message_bytes < 1 ||
       d.limits.max_message_bytes > GRPC_HARD_MAX_MESSAGE_BYTES {
        return err("grpc stream: invalid message limit");
    }
    let b0 = d.buf[d.off] as int;
    if b0 != 0 {
        return err("grpc stream: compressed messages are not supported");
    }
    let b1 = d.buf[d.off + 1] as int;
    let b2 = d.buf[d.off + 2] as int;
    let b3 = d.buf[d.off + 3] as int;
    let b4 = d.buf[d.off + 4] as int;
    if b1 > 4 || (b1 == 4 && (b2 != 0 || b3 != 0 || b4 != 0)) {
        return err("grpc stream: message exceeds configured byte limit");
    }
    let size = (b1 << 24) | (b2 << 16) | (b3 << 8) | b4;
    if size > d.limits.max_message_bytes {
        return err("grpc stream: message exceeds configured byte limit");
    }
    if avail < 5 + size {
        return ok(no_msg);
    }
    let frame = d.buf[d.off..d.off + 5 + size];
    d.off = d.off + 5 + size;
    if d.off == len(d.buf) {
        d.buf = b"";
        d.off = 0;
    } else if d.off > 4096 {
        d.buf = d.buf[d.off..len(d.buf)];
        d.off = 0;
    }
    return ok(some(GrpcMessage { wire: frame, offset: 5, size: size }));
}

// ---- Client-side streaming (server-stream, client-stream, bidi) ----

pub gc struct GrpcClientStream {
    client: http2.Client,
    limits: GrpcLimits,
    deadline: until,
    send_ch: opt[chan[bytes]],
    send_closed: bool,
    ready: chan[result[http2.Stream, str]],
    h2: opt[http2.Stream],
    decoder: GrpcFrameDecoder,
    eof: bool,
    cancelled: bool,
    status: opt[GrpcStatus],
    resp_headers: [http2.Header],
    resp_trailers: [http2.Header],
    lock: mutex,
}

fn grpc_stream_prepare_headers(
    scheme: str,
    authority: str,
    path: str,
    metadata: [http2.Header],
    limits: GrpcLimits,
    timeout_ns: int,
) -> result[[http2.Header], str] {
    if limits.max_message_bytes < 1 ||
       limits.max_message_bytes > GRPC_HARD_MAX_MESSAGE_BYTES ||
       timeout_ns <= 0 {
        return err("grpc stream: invalid message limit or timeout");
    }
    let checked = grpc_request_headers(scheme, authority, path, metadata);
    guard let _ok = checked else let e = err_of(checked) { return err(e); }
    let tr = grpc_timeout_header(timeout_ns);
    guard let timeout_val = tr else let e = err_of(tr) { return err(e); }
    let headers: [http2.Header] = [
        http2.Header { name: "content-type", value: "application/grpc" },
        http2.Header { name: "te", value: "trailers" },
        http2.Header { name: "grpc-timeout", value: timeout_val },
    ];
    return ok(headers + metadata);
}

fn grpc_open_h2_async(
    client: http2.Client,
    scheme: str,
    authority: str,
    path: str,
    headers: [http2.Header],
    body: bytes,
    body_stream: opt[chan[bytes]],
    content_length: int,
    deadline: until,
    ready: chan[result[http2.Stream, str]],
) {
    let r = http2.client_open_stream(
        client, "POST", scheme, authority, path, headers,
        body, body_stream, content_length, deadline,
    );
    chan_send(ready, r);
}

// Open a server-streaming RPC: sends one framed request message and receives
// zero or more response messages via grpc_stream_recv.
pub fn grpc_server_stream(
    client: http2.Client,
    scheme: str,
    authority: str,
    path: str,
    metadata: [http2.Header],
    protobuf: bytes,
    limits: GrpcLimits,
    timeout_ns: int,
) -> result[GrpcClientStream, str] {
    let hr = grpc_stream_prepare_headers(scheme, authority, path, metadata, limits, timeout_ns);
    guard let headers = hr else let e = err_of(hr) { return err(e); }
    let fr = grpc_frame_message(protobuf, limits);
    guard let framed = fr else let e = err_of(fr) { return err(e); }
    let dl = until_of(time.mono() + timeout_ns);
    let ready: chan[result[http2.Stream, str]] = make_chan(1);
    let no_stream: opt[chan[bytes]] = none;
    spawn grpc_open_h2_async(
        client, grpc_ascii_lower(scheme), authority, path, headers,
        framed, no_stream, len(framed), dl, ready,
    );
    let no_h2: opt[http2.Stream] = none;
    let no_st: opt[GrpcStatus] = none;
    let empty_h: [http2.Header] = [];
    let empty_t: [http2.Header] = [];
    return ok(GrpcClientStream {
        client: client,
        limits: limits,
        deadline: dl,
        send_ch: no_stream,
        send_closed: true,
        ready: ready,
        h2: no_h2,
        decoder: grpc_frame_decoder(limits),
        eof: false,
        cancelled: false,
        status: no_st,
        resp_headers: empty_h,
        resp_trailers: empty_t,
        lock: make_mutex(),
    });
}

// Open a client-streaming or bidirectional-streaming RPC. Callers send zero
// or more messages with grpc_stream_send, signal completion with
// grpc_stream_close_send, and read server messages with grpc_stream_recv
// (or use grpc_stream_close_and_recv for client-streaming).
pub fn grpc_open_stream(
    client: http2.Client,
    scheme: str,
    authority: str,
    path: str,
    metadata: [http2.Header],
    limits: GrpcLimits,
    timeout_ns: int,
) -> result[GrpcClientStream, str] {
    let hr = grpc_stream_prepare_headers(scheme, authority, path, metadata, limits, timeout_ns);
    guard let headers = hr else let e = err_of(hr) { return err(e); }
    let dl = until_of(time.mono() + timeout_ns);
    let send_ch: chan[bytes] = make_chan(16);
    let ready: chan[result[http2.Stream, str]] = make_chan(1);
    spawn grpc_open_h2_async(
        client, grpc_ascii_lower(scheme), authority, path, headers,
        b"", some(send_ch), -1, dl, ready,
    );
    let no_h2: opt[http2.Stream] = none;
    let no_st: opt[GrpcStatus] = none;
    let empty_h: [http2.Header] = [];
    let empty_t: [http2.Header] = [];
    return ok(GrpcClientStream {
        client: client,
        limits: limits,
        deadline: dl,
        send_ch: some(send_ch),
        send_closed: false,
        ready: ready,
        h2: no_h2,
        decoder: grpc_frame_decoder(limits),
        eof: false,
        cancelled: false,
        status: no_st,
        resp_headers: empty_h,
        resp_trailers: empty_t,
        lock: make_mutex(),
    });
}

pub fn grpc_stream_send(s: GrpcClientStream, protobuf: bytes) -> result[bool, str] {
    mutex_lock(s.lock);
    let cancelled = s.cancelled;
    let closed = s.send_closed;
    let ch_opt = s.send_ch;
    mutex_unlock(s.lock);
    if cancelled {
        return err("grpc stream: cancelled");
    }
    if closed {
        return err("grpc stream: send side is closed");
    }
    guard let ch = ch_opt else {
        return err("grpc stream: server-streaming RPC cannot send additional messages");
    }
    if until_hit(s.deadline) {
        return err("deadline exceeded");
    }
    let fr = grpc_frame_message(protobuf, s.limits);
    guard let framed = fr else let e = err_of(fr) { return err(e); }
    let sent = false;
    select {
        case chan_send(ch, framed) { sent = true; }
        case until(s.deadline) { sent = false; }
    }
    if !sent {
        return err("deadline exceeded");
    }
    return ok(true);
}

pub fn grpc_stream_close_send(s: GrpcClientStream) {
    mutex_lock(s.lock);
    if !s.send_closed {
        s.send_closed = true;
        if let ch = s.send_ch {
            chan_close(ch);
        }
    }
    mutex_unlock(s.lock);
}

fn grpc_stream_cancel_waiter(s: GrpcClientStream) {
    let r = chan_recv(s.ready);
    if let res = r {
        if let st = res {
            http2.stream_close(st);
        }
    }
}

// Cancel an active gRPC stream by sending HTTP/2 RST_STREAM(CANCEL).
pub fn grpc_stream_cancel(s: GrpcClientStream) {
    mutex_lock(s.lock);
    if s.cancelled {
        mutex_unlock(s.lock);
        return;
    }
    s.cancelled = true;
    if !s.send_closed {
        s.send_closed = true;
        if let ch = s.send_ch {
            chan_close(ch);
        }
    }
    let st_opt = s.h2;
    if let _existing = s.status {
        // keep final status
    } else {
        s.status = some(GrpcStatus { code: GRPC_STATUS_CANCELLED, message: "cancelled" });
    }
    mutex_unlock(s.lock);
    if let st = st_opt {
        http2.stream_close(st);
    } else {
        spawn grpc_stream_cancel_waiter(s);
    }
}

fn grpc_validate_response_headers(st: http2.Stream) -> result[bool, str] {
    if st.status != "200" {
        return err("grpc stream: HTTP status was " + st.status);
    }
    let ct = "";
    let ct_count = 0;
    for h in st.headers {
        if h.name == "content-type" {
            ct = h.value;
            ct_count = ct_count + 1;
        }
    }
    if ct_count != 1 || !grpc_is_content_type(ct) {
        return err("grpc stream: response content-type must be application/grpc");
    }
    return ok(true);
}

fn grpc_stream_ensure_open(s: GrpcClientStream) -> result[http2.Stream, str] {
    mutex_lock(s.lock);
    let existing = s.h2;
    let cancelled = s.cancelled;
    mutex_unlock(s.lock);
    if let st = existing {
        return ok(st);
    }
    if cancelled {
        return err("cancelled");
    }
    let got: opt[result[http2.Stream, str]] = none;
    let timed_out = false;
    select {
        case let v = chan_recv(s.ready) { got = v; }
        case until(s.deadline) { timed_out = true; }
    }
    if timed_out {
        mutex_lock(s.lock);
        s.status = some(GrpcStatus {
            code: GRPC_STATUS_DEADLINE_EXCEEDED,
            message: "deadline exceeded",
        });
        mutex_unlock(s.lock);
        spawn grpc_stream_cancel_waiter(s);
        return err("deadline exceeded");
    }
    guard let res = got else {
        return err("grpc stream: open channel closed");
    }
    guard let st = res else let e = err_of(res) {
        if e == "timeout" {
            mutex_lock(s.lock);
            s.status = some(GrpcStatus {
                code: GRPC_STATUS_DEADLINE_EXCEEDED,
                message: "deadline exceeded",
            });
            mutex_unlock(s.lock);
            return err("deadline exceeded");
        }
        return err(e);
    }
    let vr = grpc_validate_response_headers(st);
    guard let _ok = vr else let e = err_of(vr) {
        http2.stream_close(st);
        return err(e);
    }
    mutex_lock(s.lock);
    s.h2 = some(st);
    s.resp_headers = st.headers;
    let was_cancelled = s.cancelled;
    mutex_unlock(s.lock);
    if was_cancelled {
        http2.stream_close(st);
        return err("cancelled");
    }
    return ok(st);
}

// Receive the next message on the stream. Returns ok(none) on clean EOF,
// after which grpc_stream_status(s) holds the final gRPC status from trailers.
pub fn grpc_stream_recv(s: GrpcClientStream) -> result[opt[GrpcMessage], str] {
    let no_msg: opt[GrpcMessage] = none;
    if s.eof {
        return ok(no_msg);
    }
    let or = grpc_stream_ensure_open(s);
    guard let st = or else let e = err_of(or) { return err(e); }

    while true {
        let nr = grpc_decoder_next(s.decoder);
        guard let msg_opt = nr else let e = err_of(nr) {
            http2.stream_close(st);
            return err(e);
        }
        if let msg = msg_opt {
            return ok(some(msg));
        }
        let rr = http2.stream_read(st, s.deadline);
        guard let chunk_opt = rr else let e = err_of(rr) {
            if e == "timeout" {
                mutex_lock(s.lock);
                s.status = some(GrpcStatus {
                    code: GRPC_STATUS_DEADLINE_EXCEEDED,
                    message: "deadline exceeded",
                });
                mutex_unlock(s.lock);
                http2.stream_close(st);
                return err("deadline exceeded");
            }
            return err(e);
        }
        guard let chunk = chunk_opt else {
            s.eof = true;
            if grpc_decoder_has_trailing_bytes(s.decoder) {
                return err("grpc stream: truncated message at EOF");
            }
            let trs = http2.stream_trailers(st);
            let status_src = trs;
            if len(status_src) == 0 {
                status_src = st.headers;
            }
            let sr = grpc_status_from_trailers(status_src);
            guard let final_st = sr else let e = err_of(sr) { return err(e); }
            mutex_lock(s.lock);
            s.resp_trailers = trs;
            s.status = some(final_st);
            mutex_unlock(s.lock);
            return ok(no_msg);
        }
        grpc_decoder_feed(s.decoder, chunk);
    }
    return ok(no_msg);
}

pub fn grpc_stream_status(s: GrpcClientStream) -> opt[GrpcStatus] {
    mutex_lock(s.lock);
    let st = s.status;
    mutex_unlock(s.lock);
    return st;
}

pub fn grpc_stream_trailers(s: GrpcClientStream) -> [http2.Header] {
    mutex_lock(s.lock);
    let trs = s.resp_trailers;
    mutex_unlock(s.lock);
    return trs;
}

// Client-streaming helper: closes the client send side, reads the single
// server response message, drains trailers, and returns GrpcCallResponse.
pub fn grpc_stream_close_and_recv(s: GrpcClientStream) -> result[GrpcCallResponse, str] {
    grpc_stream_close_send(s);
    let first = grpc_stream_recv(s);
    guard let msg_opt = first else let e = err_of(first) {
        if e == "deadline exceeded" {
            let no_m: opt[GrpcMessage] = none;
            return ok(GrpcCallResponse {
                status: GrpcStatus { code: GRPC_STATUS_DEADLINE_EXCEEDED, message: "deadline exceeded" },
                message: no_m,
            });
        }
        return err(e);
    }
    if let msg = msg_opt {
        let second = grpc_stream_recv(s);
        guard let extra = second else let e = err_of(second) { return err(e); }
        if let _m2 = extra {
            grpc_stream_cancel(s);
            return err("grpc client stream: server sent more than one response message");
        }
        guard let st = grpc_stream_status(s) else {
            return err("grpc client stream: missing final status");
        }
        return ok(GrpcCallResponse { status: st, message: some(msg) });
    }
    guard let st = grpc_stream_status(s) else {
        return err("grpc client stream: missing final status");
    }
    let no_m: opt[GrpcMessage] = none;
    if st.code == GRPC_STATUS_OK {
        return err("grpc client stream: successful response has no message");
    }
    return ok(GrpcCallResponse { status: st, message: no_m });
}

// ---- Server-side streaming (server-stream, client-stream, bidi) ----

pub gc struct GrpcServerStream {
    stream: int,
    wch: chan[http2.WMsg],
    limits: GrpcLimits,
    headers_sent: bool,
    finished: bool,
    deadline: until,
    timeout_ns: opt[int],
}

// Validate incoming gRPC streaming request headers and extract optional
// grpc-timeout in nanoseconds.
pub fn grpc_parse_stream_headers(
    method: str,
    scheme: str,
    authority: str,
    path: str,
    headers: [http2.Header],
) -> result[opt[int], str] {
    if method != "POST" {
        return err("grpc request: method must be POST");
    }
    if !grpc_valid_method_path(path) {
        return err("grpc request: path must be /service/method");
    }
    if (scheme != "http" && scheme != "https") || !grpc_valid_authority(authority) {
        return err("grpc request: invalid scheme or authority");
    }
    let ct = "";
    let ct_count = 0;
    let te_count = 0;
    let timeout_count = 0;
    let timeout_ns: opt[int] = none;
    let metadata: [http2.Header] = [];
    for h in headers {
        if h.name == "content-type" {
            ct = h.value;
            ct_count = ct_count + 1;
        } else if h.name == "te" {
            te_count = te_count + 1;
            if grpc_ascii_lower(h.value) != "trailers" {
                return err("grpc request: te must be trailers");
            }
        } else if h.name == "grpc-encoding" {
            if grpc_ascii_lower(h.value) != "identity" {
                return err("grpc request: compressed messages are not supported");
            }
        } else if h.name == "grpc-timeout" {
            timeout_count = timeout_count + 1;
            if timeout_count > 1 {
                return err("grpc request: duplicate grpc-timeout");
            }
            let pr = grpc_parse_timeout(h.value);
            guard let ns = pr else let e = err_of(pr) {
                return err("grpc request: invalid grpc-timeout: " + e);
            }
            timeout_ns = some(ns);
        } else if strings.has_prefix(h.name, "grpc-") {
            if !grpc_valid_metadata_name(h.name) || !grpc_header_value(h.value) {
                return err("grpc request: invalid gRPC metadata header");
            }
        } else if h.name != "content-length" {
            push(metadata, h);
        }
    }
    if ct_count != 1 || !grpc_is_content_type(ct) {
        return err("grpc request: content-type must be application/grpc");
    }
    if te_count != 1 {
        return err("grpc request: exactly one te: trailers field is required");
    }
    let mr = grpc_validate_metadata(metadata);
    guard let _ok = mr else let e = err_of(mr) { return err(e); }
    return ok(timeout_ns);
}

pub fn grpc_server_stream_new(
    stream: int,
    wch: chan[http2.WMsg],
    limits: GrpcLimits,
    timeout_ns: opt[int],
) -> GrpcServerStream {
    let dl = until_never();
    if let ns = timeout_ns {
        dl = until_of(time.mono() + ns);
    }
    return GrpcServerStream {
        stream: stream,
        wch: wch,
        limits: limits,
        headers_sent: false,
        finished: false,
        deadline: dl,
        timeout_ns: timeout_ns,
    };
}

pub fn grpc_server_deadline_exceeded(ss: GrpcServerStream) -> bool {
    return until_hit(ss.deadline);
}

pub fn grpc_server_send_headers(ss: GrpcServerStream, extra: [http2.Header]) -> result[bool, str] {
    if ss.finished {
        return err("grpc server stream: already finished");
    }
    if ss.headers_sent {
        return ok(true);
    }
    let vr = grpc_validate_metadata(extra);
    guard let _ok = vr else let e = err_of(vr) { return err(e); }
    let hdrs: [http2.Header] = [
        http2.Header { name: "content-type", value: "application/grpc" },
    ];
    let msg = http2.stream_open_response_msg(ss.stream, "200", hdrs + extra, false);
    chan_send(ss.wch, msg);
    ss.headers_sent = true;
    return ok(true);
}

pub fn grpc_server_send(ss: GrpcServerStream, protobuf: bytes) -> result[bool, str] {
    if ss.finished {
        return err("grpc server stream: already finished");
    }
    if !ss.headers_sent {
        let empty: [http2.Header] = [];
        let hr = grpc_server_send_headers(ss, empty);
        guard let _ok = hr else let e = err_of(hr) { return err(e); }
    }
    let fr = grpc_frame_message(protobuf, ss.limits);
    guard let framed = fr else let e = err_of(fr) { return err(e); }
    let ack: chan[bool] = make_chan(1);
    chan_send(ss.wch, http2.stream_data_sync_msg(ss.stream, framed, false, ack));
    let _ = chan_recv(ack);
    return ok(true);
}

// End a server stream with grpc-status, optional grpc-message, and optional
// trailing metadata. Sends trailers-only when no headers/messages were sent.
pub fn grpc_server_finish(
    ss: GrpcServerStream,
    code: int,
    message: str,
    trailers: [http2.Header],
) -> result[bool, str] {
    if ss.finished {
        return err("grpc server stream: already finished");
    }
    if code < GRPC_STATUS_OK || code > GRPC_STATUS_UNAUTHENTICATED {
        return err("grpc server stream: status must be 0..16");
    }
    if len(message) > GRPC_MAX_STATUS_MESSAGE_BYTES {
        return err("grpc server stream: status message exceeds 4096 bytes");
    }
    let vr = grpc_validate_metadata(trailers);
    guard let _ok = vr else let e = err_of(vr) { return err(e); }

    let out_hs: [http2.Header] = [];
    if !ss.headers_sent {
        push(out_hs, http2.Header { name: ":status", value: "200" });
        push(out_hs, http2.Header { name: "content-type", value: "application/grpc" });
    }
    push(out_hs, http2.Header { name: "grpc-status", value: to_str(code) });
    if len(message) > 0 {
        push(out_hs, http2.Header { name: "grpc-message", value: encoding.url_encode(message) });
    }
    for h in trailers {
        push(out_hs, h);
    }
    let blk = http2.encode_block(out_hs);
    if len(blk) > http2.DEFAULT_MAX_FRAME {
        return err("grpc server stream: trailer block exceeds 16384 octets");
    }
    let frame = http2.header_bytes(
        http2.T_HEADERS,
        http2.FLAG_END_HEADERS | http2.FLAG_END_STREAM,
        ss.stream,
        len(blk),
    ) + blk;
    chan_send(ss.wch, http2.raw_msg(frame));
    ss.headers_sent = true;
    ss.finished = true;
    return ok(true);
}

// Abort a server stream with an HTTP/2 RST_STREAM frame (e.g. http2.E_CANCEL).
pub fn grpc_server_reset(ss: GrpcServerStream, http2_err_code: int) {
    if ss.finished {
        return;
    }
    ss.finished = true;
    chan_send(ss.wch, http2.raw_msg(http2.rst_stream(ss.stream, http2_err_code)));
}
