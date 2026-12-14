import "http2";
import "time";

fn test_grpc_frame_decoder_incremental_and_multi() {
    let limits = grpc_default_limits();
    let d = grpc_frame_decoder(limits);

    let f1r = grpc_frame_message(b"hello", limits);
    guard let f1 = f1r else let e = err_of(f1r) { panic(e); }
    let f2r = grpc_frame_message(b"", limits);
    guard let f2 = f2r else let e = err_of(f2r) { panic(e); }
    let f3r = grpc_frame_message(b"world!", limits);
    guard let f3 = f3r else let e = err_of(f3r) { panic(e); }

    // Feed first frame 1 byte at a time.
    let got_first = false;
    for i in 0..len(f1) {
        grpc_decoder_feed(d, f1[i..i + 1]);
        let nr = grpc_decoder_next(d);
        guard let opt_m = nr else let e = err_of(nr) { panic(e); }
        if i + 1 < len(f1) {
            if let _ = opt_m { panic("incomplete frame should yield none"); }
            assert(grpc_decoder_has_trailing_bytes(d), "partial bytes tracked");
        } else {
            guard let m = opt_m else { panic("expected first message"); }
            assert(grpc_message_bytes(m) == b"hello", "first message payload");
            assert(!grpc_decoder_has_trailing_bytes(d), "clean boundary after first");
            got_first = true;
        }
    }
    assert(got_first, "decoded first message");

    // Feed two frames concatenated in one chunk.
    grpc_decoder_feed(d, f2 + f3);
    let r2 = grpc_decoder_next(d);
    guard let o2 = r2 else let e = err_of(r2) { panic(e); }
    guard let m2 = o2 else { panic("expected empty message"); }
    assert(grpc_message_bytes(m2) == b"", "empty message payload");

    let r3 = grpc_decoder_next(d);
    guard let o3 = r3 else let e = err_of(r3) { panic(e); }
    guard let m3 = o3 else { panic("expected third message"); }
    assert(grpc_message_bytes(m3) == b"world!", "third message payload");
    assert(!grpc_decoder_has_trailing_bytes(d), "clean boundary at end");

    let r4 = grpc_decoder_next(d);
    guard let o4 = r4 else let e = err_of(r4) { panic(e); }
    if let _ = o4 { panic("empty decoder should yield none"); }
}

fn test_grpc_frame_decoder_rejects_compressed_and_oversized() {
    let small = GrpcLimits { max_message_bytes: 8 };
    let d1 = grpc_frame_decoder(small);
    grpc_decoder_feed(d1, b"\x01\x00\x00\x00\x02hi");
    assert(is_err(grpc_decoder_next(d1)), "compressed flag rejected");

    let d2 = grpc_frame_decoder(small);
    grpc_decoder_feed(d2, b"\x00\x00\x00\x00\x09123456789");
    assert(is_err(grpc_decoder_next(d2)), "oversized message rejected");

    let d3 = grpc_frame_decoder(small);
    grpc_decoder_feed(d3, b"\x00\x00\x00\x00\x04ab");
    let nr = grpc_decoder_next(d3);
    guard let o = nr else let e = err_of(nr) { panic(e); }
    if let _ = o { panic("truncated frame should yield none"); }
    assert(grpc_decoder_has_trailing_bytes(d3), "truncated frame has trailing bytes");
}

fn test_grpc_parse_stream_headers() {
    let good = grpc_parse_stream_headers(
        "POST", "https", "api.example:443", "/sample.Chat/Stream",
        [
            http2.Header { name: "content-type", value: "application/grpc+proto" },
            http2.Header { name: "te", value: "trailers" },
            http2.Header { name: "grpc-timeout", value: "250m" },
            http2.Header { name: "x-client", value: "slang" },
        ],
    );
    guard let t_opt = good else let e = err_of(good) { panic(e); }
    guard let ns = t_opt else { panic("expected parsed timeout"); }
    assert(ns == 250000000, "250m timeout parsed to 250ms in ns");

    let no_timeout = grpc_parse_stream_headers(
        "POST", "https", "api.example:443", "/sample.Chat/Stream",
        [
            http2.Header { name: "content-type", value: "application/grpc" },
            http2.Header { name: "te", value: "trailers" },
        ],
    );
    guard let t_none = no_timeout else let e = err_of(no_timeout) { panic(e); }
    if let _ = t_none { panic("missing grpc-timeout should yield none"); }

    assert(is_err(grpc_parse_stream_headers(
        "GET", "https", "api.example:443", "/sample.Chat/Stream",
        [
            http2.Header { name: "content-type", value: "application/grpc" },
            http2.Header { name: "te", value: "trailers" },
        ],
    )), "non-POST rejected");

    assert(is_err(grpc_parse_stream_headers(
        "POST", "https", "api.example:443", "/sample.Chat/Stream",
        [
            http2.Header { name: "content-type", value: "application/grpc" },
            http2.Header { name: "te", value: "trailers" },
            http2.Header { name: "grpc-encoding", value: "gzip" },
        ],
    )), "unsupported grpc-encoding rejected");

    assert(is_err(grpc_parse_stream_headers(
        "POST", "https", "api.example:443", "/sample.Chat/Stream",
        [
            http2.Header { name: "content-type", value: "application/grpc" },
            http2.Header { name: "te", value: "trailers" },
            http2.Header { name: "grpc-timeout", value: "1S" },
            http2.Header { name: "grpc-timeout", value: "2S" },
        ],
    )), "duplicate grpc-timeout rejected");
}

fn drain_server_wmsgs(wch: chan[http2.WMsg], count: int, out: chan[[http2.WMsg]]) {
    let msgs: [http2.WMsg] = [];
    for _i in 0..count {
        guard let m = chan_recv(wch) else { break; }
        push(msgs, m);
        if let ack = m.ack {
            chan_send(ack, true);
        }
    }
    chan_send(out, msgs);
}

fn test_grpc_server_stream_lifecycle() {
    let wch: chan[http2.WMsg] = make_chan(8);
    let collected: chan[[http2.WMsg]] = make_chan(1);
    spawn drain_server_wmsgs(wch, 3, collected);

    let no_to: opt[int] = none;
    let ss = grpc_server_stream_new(3, wch, grpc_default_limits(), no_to);
    assert(!grpc_server_deadline_exceeded(ss), "no timeout never exceeds deadline");

    assert(is_ok(grpc_server_send_headers(ss, [
        http2.Header { name: "x-server", value: "slang" },
    ])), "send headers");
    assert(is_ok(grpc_server_send(ss, b"msg1")), "send data");
    assert(is_ok(grpc_server_finish(ss, GRPC_STATUS_OK, "all good", [
        http2.Header { name: "x-trail", value: "done" },
    ])), "finish stream");
    assert(is_err(grpc_server_send(ss, b"late")), "send after finish rejected");
    assert(is_err(grpc_server_finish(ss, GRPC_STATUS_OK, "", [])), "double finish rejected");

    guard let msgs = chan_recv(collected) else { panic("missing collected messages"); }
    assert(len(msgs) == 3, "headers + data + trailers emitted");
    assert(msgs[0].kind == http2.W_STREAM_OPEN, "first msg opens response headers");
    assert(msgs[1].kind == http2.W_STREAM_DATA, "second msg sends framed DATA");
    assert(msgs[1].body == b"\x00\x00\x00\x00\x04msg1", "framed DATA payload");
    assert(msgs[2].kind == http2.W_RAW, "third msg sends trailers HEADERS frame");
    // Decode trailer frame header + HPACK block
    let fhr = http2.decode(msgs[2].head, 0, http2.DEFAULT_MAX_FRAME);
    guard let fh = fhr else let e = err_of(fhr) { panic(e); }
    assert(fh.ftype == http2.T_HEADERS, "trailers frame is HEADERS");
    assert((fh.flags & http2.FLAG_END_STREAM) != 0, "trailers frame sets END_STREAM");
    assert(fh.stream == 3, "trailers frame targets stream 3");
    let dec = http2.decoder_new(4096);
    let dr = http2.decode_block(dec, fh.payload, 32);
    guard let ths = dr else let e = err_of(dr) { panic(e); }
    let sr = grpc_status_from_trailers(ths);
    guard let st = sr else let e = err_of(sr) { panic(e); }
    assert(st.code == GRPC_STATUS_OK && st.message == "all good", "decoded trailer status");
}

fn test_grpc_server_stream_trailers_only_and_reset_and_deadline() {
    // Trailers-only error response (no prior headers or messages)
    let wch1: chan[http2.WMsg] = make_chan(4);
    let ss1 = grpc_server_stream_new(5, wch1, grpc_default_limits(), some(1000000));
    time.sleep(5000000);
    assert(grpc_server_deadline_exceeded(ss1), "short deadline exceeded");
    assert(is_ok(grpc_server_finish(ss1, GRPC_STATUS_DEADLINE_EXCEEDED, "too slow", [])),
           "trailers-only finish");
    guard let m1 = chan_recv(wch1) else { panic("missing trailers-only msg"); }
    assert(m1.kind == http2.W_RAW, "trailers-only raw frame");
    let dec = http2.decoder_new(4096);
    let fhr1 = http2.decode(m1.head, 0, http2.DEFAULT_MAX_FRAME);
    guard let fh1 = fhr1 else let e = err_of(fhr1) { panic(e); }
    let dr = http2.decode_block(dec, fh1.payload, 32);
    guard let ths = dr else let e = err_of(dr) { panic(e); }
    assert(ths[0].name == ":status" && ths[0].value == "200", "trailers-only :status 200");
    assert(ths[1].name == "content-type" && ths[1].value == "application/grpc",
           "trailers-only content-type");
    let sr = grpc_status_from_trailers(ths);
    guard let st = sr else let e = err_of(sr) { panic(e); }
    assert(st.code == GRPC_STATUS_DEADLINE_EXCEEDED && st.message == "too slow",
           "trailers-only status");

    // Reset sends RST_STREAM and prevents further writes
    let wch2: chan[http2.WMsg] = make_chan(4);
    let no_to: opt[int] = none;
    let ss2 = grpc_server_stream_new(7, wch2, grpc_default_limits(), no_to);
    grpc_server_reset(ss2, http2.E_CANCEL);
    assert(is_err(grpc_server_send(ss2, b"x")), "send after reset rejected");
    guard let m2 = chan_recv(wch2) else { panic("missing rst msg"); }
    let fhr2 = http2.decode(m2.head, 0, http2.DEFAULT_MAX_FRAME);
    guard let fh2 = fhr2 else let e = err_of(fhr2) { panic(e); }
    assert(fh2.ftype == http2.T_RST_STREAM && fh2.stream == 7, "RST_STREAM frame");
}
