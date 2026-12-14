import "grpc";
import "http2";
import "net";
import "proc";
import "time";

fn require(ok: bool, message: str) {
    if !ok { panic("gRPC Go interop failed: " + message); }
}

let cert_result = proc.getenv("GRPC_TEST_CERT");
guard let cert = cert_result else { panic("GRPC_TEST_CERT is required"); }
let context_result = net.tls_client_ctx(cert);
guard let context = context_result else let e = err_of(context_result) { panic(e); }
let alpn_result = net.tls_ctx_alpn(context, "h2");
guard let _alpn = alpn_result else let e = err_of(alpn_result) { panic(e); }
let dial_result = net.tls_dial("localhost", 18443, context);
guard let ssl = dial_result else let e = err_of(dial_result) { panic(e); }
require(http2.alpn_is_h2(net.tls_alpn(ssl)), "TLS chose h2");

let transport = http2.transport_tls(ssl);
let reader = http2.reader_new();
let conn = http2.conn_new();
let writer: chan[http2.WMsg] = make_chan(16);
let h2_limits = http2.default_limits();
spawn http2.writer_task(transport, writer, h2_limits.write);
let started = grpc.grpc_client_start(conn, reader, transport, writer, h2_limits);
guard let _started = started else let e = err_of(started) { panic(e); }

let user = new_User();
user.id = 17;
user.name = "Ada";
let codec_limits = grpc.proto_default_limits();
let encoded_result = encode_User(user, codec_limits);
guard let encoded = encoded_result else let e = err_of(encoded_result) { panic(e); }
let call_result = grpc.grpc_unary_call(
    conn, reader, transport, writer, 1, "https", "localhost:18443",
    "/sample.UserService/Get",
    [http2.Header { name: "x-request-id", value: "rpc-1" }],
    encoded, grpc.grpc_default_limits(), 2000000000);
guard let call = call_result else let e = err_of(call_result) { panic(e); }
require(call.status.code == grpc.GRPC_STATUS_OK, "RPC status");
require(call.status.message == "interop ok", "percent-decoded status message");
guard let response_message = call.message else { panic("response message is missing"); }
let decoded_result = decode_User(grpc.grpc_message_bytes(response_message), codec_limits);
guard let decoded = decoded_result else let e = err_of(decoded_result) { panic(e); }
require(decoded.id == 17 && decoded.name == "Ada", "generated protobuf round trip");
net.tls_close(ssl);
chan_close(writer);
println("Go TLS HTTP/2 unary gRPC interop passed");

// Many calls at once on ONE connection through http2.Client: each is its
// own stream, and Go's server answers them concurrently.
fn concurrent_call(client: http2.Client, encoded: bytes, out: chan[str]) {
    let r = grpc.grpc_call(client, "https", "localhost:18443",
        "/sample.UserService/Get",
        [http2.Header { name: "x-request-id", value: "rpc-1" }],
        encoded, grpc.grpc_default_limits(), 2000000000);
    guard let call = r else let e = err_of(r) { chan_send(out, e); return; }
    if call.status.code != grpc.GRPC_STATUS_OK || call.status.message != "interop ok" {
        chan_send(out, "status " + to_str(call.status.code));
        return;
    }
    guard let m = call.message else { chan_send(out, "no message"); return; }
    let d = decode_User(grpc.grpc_message_bytes(m), grpc.proto_default_limits());
    guard let u = d else let e = err_of(d) { chan_send(out, e); return; }
    if u.id != 17 || u.name != "Ada" { chan_send(out, "wrong message"); return; }
    chan_send(out, "");
}

let dial2 = net.tls_dial("localhost", 18443, context);
guard let ssl2 = dial2 else let e = err_of(dial2) { panic(e); }
let client_result = http2.client_start(http2.transport_tls(ssl2), h2_limits);
guard let client = client_result else let e = err_of(client_result) { panic(e); }
let results: chan[str] = make_chan(16);
for i in 0..10 {
    spawn concurrent_call(client, encoded, results);
}
for i in 0..10 {
    let got = chan_recv(results) ?? "closed";
    require(got == "", "concurrent call: " + got);
}
println("Go TLS HTTP/2 multiplexed gRPC interop passed");

// 1. Server-streaming: 1 request -> 3 streamed protobuf messages + trailers.
let list_req = new_User();
list_req.id = 100;
list_req.name = "Ada";
let list_enc_r = encode_User(list_req, codec_limits);
guard let list_enc = list_enc_r else let e = err_of(list_enc_r) { panic(e); }
let ssr = grpc.grpc_server_stream(
    client, "https", "localhost:18443", "/sample.UserService/List",
    [], list_enc, grpc.grpc_default_limits(), 2000000000);
guard let ss = ssr else let e = err_of(ssr) { panic(e); }
let list_count = 0;
while true {
    let rr = grpc.grpc_stream_recv(ss);
    guard let msg_opt = rr else let e = err_of(rr) { panic("server-stream recv: " + e); }
    guard let msg = msg_opt else { break; }
    let dr = decode_User(grpc.grpc_message_bytes(msg), codec_limits);
    guard let u = dr else let e = err_of(dr) { panic(e); }
    list_count = list_count + 1;
    require(u.id == 100 + list_count, "server-stream user id");
    require(u.name == "Ada-" + to_str(list_count), "server-stream user name");
}
require(list_count == 3, "server-stream received 3 messages");
guard let ss_st = grpc.grpc_stream_status(ss) else { panic("missing server-stream status"); }
require(ss_st.code == grpc.GRPC_STATUS_OK && ss_st.message == "list ok", "server-stream trailer status");
println("Go TLS HTTP/2 server-streaming gRPC interop passed");

// 2. Client-streaming: 3 streamed requests -> close_and_recv -> 1 summary response.
let csr = grpc.grpc_open_stream(
    client, "https", "localhost:18443", "/sample.UserService/Upload",
    [], grpc.grpc_default_limits(), 2000000000);
guard let cs = csr else let e = err_of(csr) { panic(e); }
for i in 1..4 {
    let u = new_User();
    u.id = i * 10;
    u.name = "item-" + to_str(i);
    let er = encode_User(u, codec_limits);
    guard let eb = er else let e = err_of(er) { panic(e); }
    let sr = grpc.grpc_stream_send(cs, eb);
    guard let _ok = sr else let e = err_of(sr) { panic("client-stream send: " + e); }
}
let upload_r = grpc.grpc_stream_close_and_recv(cs);
guard let upload_resp = upload_r else let e = err_of(upload_r) { panic("client-stream recv: " + e); }
require(upload_resp.status.code == grpc.GRPC_STATUS_OK && upload_resp.status.message == "upload ok",
        "client-stream status");
guard let upload_msg = upload_resp.message else { panic("client-stream missing response message"); }
let upload_dec = decode_User(grpc.grpc_message_bytes(upload_msg), codec_limits);
guard let upload_u = upload_dec else let e = err_of(upload_dec) { panic(e); }
require(upload_u.id == 60 && upload_u.name == "uploaded-3", "client-stream summary");
println("Go TLS HTTP/2 client-streaming gRPC interop passed");

// 3. Bidirectional-streaming: interleaved send + recv before close_send.
let bsr = grpc.grpc_open_stream(
    client, "https", "localhost:18443", "/sample.UserService/Chat",
    [], grpc.grpc_default_limits(), 2000000000);
guard let bs = bsr else let e = err_of(bsr) { panic(e); }
for i in 1..4 {
    let u = new_User();
    u.id = 200 + i;
    u.name = "ping-" + to_str(i);
    let er = encode_User(u, codec_limits);
    guard let eb = er else let e = err_of(er) { panic(e); }
    let sr = grpc.grpc_stream_send(bs, eb);
    guard let _ok = sr else let e = err_of(sr) { panic("bidi send: " + e); }
    let rr = grpc.grpc_stream_recv(bs);
    guard let msg_opt = rr else let e = err_of(rr) { panic("bidi recv: " + e); }
    guard let msg = msg_opt else { panic("bidi unexpected EOF"); }
    let dr = decode_User(grpc.grpc_message_bytes(msg), codec_limits);
    guard let echo_u = dr else let e = err_of(dr) { panic(e); }
    require(echo_u.id == 200 + i && echo_u.name == "ping-" + to_str(i), "bidi echo round trip");
}
grpc.grpc_stream_close_send(bs);
let bidi_eof = grpc.grpc_stream_recv(bs);
guard let bidi_opt = bidi_eof else let e = err_of(bidi_eof) { panic("bidi eof: " + e); }
if let _extra = bidi_opt { panic("bidi expected EOF"); }
guard let bs_st = grpc.grpc_stream_status(bs) else { panic("missing bidi status"); }
require(bs_st.code == grpc.GRPC_STATUS_OK && bs_st.message == "chat ok", "bidi trailer status");
println("Go TLS HTTP/2 bidi-streaming gRPC interop passed");

// 4. grpc-timeout deadline propagation -> DEADLINE_EXCEEDED.
let slow_r = grpc.grpc_server_stream(
    client, "https", "localhost:18443", "/sample.UserService/Slow",
    [], encoded, grpc.grpc_default_limits(), 50000000);
guard let slow_s = slow_r else let e = err_of(slow_r) { panic(e); }
let slow_recv = grpc.grpc_stream_recv(slow_s);
if let _ok = slow_recv { panic("slow stream should time out"); }
guard let slow_st = grpc.grpc_stream_status(slow_s) else { panic("missing deadline status"); }
require(slow_st.code == grpc.GRPC_STATUS_DEADLINE_EXCEEDED, "deadline exceeded status code");
println("Go TLS HTTP/2 gRPC deadline interop passed");

// 5. RST_STREAM cancellation: read 2 messages, cancel, verify Go observed cancel.
let inf_r = grpc.grpc_server_stream(
    client, "https", "localhost:18443", "/sample.UserService/Infinite",
    [], encoded, grpc.grpc_default_limits(), 2000000000);
guard let inf_s = inf_r else let e = err_of(inf_r) { panic(e); }
for i in 1..3 {
    let rr = grpc.grpc_stream_recv(inf_s);
    guard let msg_opt = rr else let e = err_of(rr) { panic("infinite recv: " + e); }
    guard let msg = msg_opt else { panic("infinite unexpected EOF"); }
    let dr = decode_User(grpc.grpc_message_bytes(msg), codec_limits);
    guard let u = dr else let e = err_of(dr) { panic(e); }
    require(u.id == i, "infinite stream tick id");
}
grpc.grpc_stream_cancel(inf_s);
guard let inf_st = grpc.grpc_stream_status(inf_s) else { panic("missing cancel status"); }
require(inf_st.code == grpc.GRPC_STATUS_CANCELLED, "cancelled status code");
time.sleep(50000000);
let cc_r = grpc.grpc_call(
    client, "https", "localhost:18443", "/sample.UserService/CancelCount",
    [], encoded, grpc.grpc_default_limits(), 2000000000);
guard let cc_resp = cc_r else let e = err_of(cc_r) { panic("cancel count call: " + e); }
guard let cc_msg = cc_resp.message else { panic("missing cancel count message"); }
let cc_dec = decode_User(grpc.grpc_message_bytes(cc_msg), codec_limits);
guard let cc_u = cc_dec else let e = err_of(cc_dec) { panic(e); }
require(cc_u.id >= 1, "server observed RST_STREAM cancellation");
println("Go TLS HTTP/2 gRPC RST_STREAM cancel interop passed");

http2.client_close(client);
