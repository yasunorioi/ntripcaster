//! tests/test_server.zig — server.zig / source.zig / client.zig の統合テスト
//!
//! テスト内容:
//!   - GET / → SOURCETABLE 200 OK
//!   - 不正リクエスト → 400 Bad Request
//!   - SOURCE 不正パスワード → ERROR
//!   - SOURCE 正常接続 → OK
//!   - CLIENT マウント不存在 → 404
//!   - CLIENT 認証失敗 → 401
//!   - SOURCE + CLIENT → RTCMリレー
//!   - オープンマウント → 認証なしで接続可能

const std = @import("std");
const ntripcaster = @import("ntripcaster");
const parser = ntripcaster.config;
const server_mod = ntripcaster.server;

// ── テストヘルパー ────────────────────────────────────────────────────────────

fn makeTestConfig(alloc: std.mem.Allocator) !parser.Config {
    const content =
        \\encoder_password testpass
        \\/RELAY:user1:pass1
        \\/OPEN
    ;
    return parser.parse(alloc, content);
}

/// サーバーを起動し、listen() の準備完了まで待ってスレッドを返す。
fn startServer(state: *server_mod.ServerState) !std.Thread {
    const t = try std.Thread.spawn(.{}, server_mod.listen, .{state});
    try state.started_event.timedWait(2 * std.time.ns_per_s);
    return t;
}

/// バインドされた実際のポート番号を返す（started_event 後に呼ぶこと）。
fn boundPort(state: *const server_mod.ServerState) u16 {
    return state.listen_address.getPort();
}

/// 接続して request を送り、レスポンスの先頭を resp_buf に読む。
fn reqResp(port: u16, request: []const u8, resp_buf: []u8) !usize {
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);
    var conn = try ntripcaster.io.tcpConnectToAddress(addr);
    defer conn.close();
    try conn.writeAll(request);
    ntripcaster.os.sleep(60 * std.time.ns_per_ms);
    return conn.read(resp_buf);
}

// ── sourcetable ───────────────────────────────────────────────────────────────

test "GET / returns SOURCETABLE 200 OK" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    var buf: [512]u8 = undefined;
    const n = try reqResp(
        boundPort(&state),
        "GET / HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "SOURCETABLE 200 OK"));
}

// ── 不正リクエスト ─────────────────────────────────────────────────────────────

test "invalid request returns 400" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    var buf: [128]u8 = undefined;
    const n = try reqResp(
        boundPort(&state),
        "GARBAGE\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.0 400"));
}

// ── SOURCE 不正パスワード ──────────────────────────────────────────────────────

test "SOURCE wrong password returns ERROR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    var buf: [64]u8 = undefined;
    const n = try reqResp(
        boundPort(&state),
        "SOURCE wrongpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "ERROR"));
}

// ── SOURCE 正常接続 ────────────────────────────────────────────────────────────

test "SOURCE correct password returns OK" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();

    try src.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");

    var buf: [16]u8 = undefined;
    const n = try src.read(&buf);
    try std.testing.expectEqualStrings("OK\r\n", buf[0..n]);
}

// ── CLIENT マウント不存在 ──────────────────────────────────────────────────────

test "client unknown mount returns 404" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    var buf: [128]u8 = undefined;
    const n = try reqResp(
        boundPort(&state),
        "GET /NOMOUNT HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.0 404"));
}

// ── CLIENT 認証失敗 ────────────────────────────────────────────────────────────

test "client wrong credentials returns 401" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // ソース接続
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();
    try src.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok: [8]u8 = undefined;
    _ = try src.read(&ok); // "OK\r\n"

    // 不正クレデンシャル "bad:wrong" = YmFkOndyb25n
    var buf: [128]u8 = undefined;
    const n = try reqResp(
        port,
        "GET /RELAY HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\nAuthorization: Basic YmFkOndyb25n\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.0 401"));
}

// ── SOURCE → CLIENT RTCMリレー ────────────────────────────────────────────────

test "source to client RTCM relay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // ── ソース接続 ────────────────────────────────────────────────────────────
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();
    try src.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok: [8]u8 = undefined;
    const ok_n = try src.read(&ok);
    try std.testing.expectEqualStrings("OK\r\n", ok[0..ok_n]);

    // ── クライアント接続（user1:pass1 = dXNlcjE6cGFzczE=） ──────────────────
    var cli = try ntripcaster.io.tcpConnectToAddress(addr);
    defer cli.close();
    try cli.writeAll(
        "GET /RELAY HTTP/1.0\r\n" ++
            "User-Agent: NTRIP test/1.0\r\n" ++
            "Authorization: Basic dXNlcjE6cGFzczE=\r\n" ++
            "\r\n",
    );
    var icy: [32]u8 = undefined;
    const icy_n = try cli.read(&icy);
    try std.testing.expect(std.mem.startsWith(u8, icy[0..icy_n], "ICY 200 OK"));

    // ── RTCMデータ送信 → 受信確認 ─────────────────────────────────────────────
    const rtcm: []const u8 = &.{ 0xD3, 0x00, 0x04, 0xAA, 0xBB, 0xCC, 0xDD };
    try src.writeAll(rtcm);
    ntripcaster.os.sleep(80 * std.time.ns_per_ms);

    var data: [64]u8 = undefined;
    const data_n = try cli.read(&data);
    try std.testing.expectEqualSlices(u8, rtcm, data[0..data_n]);
}

// ── オープンマウント ──────────────────────────────────────────────────────────

test "open mount allows unauthenticated client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // ソース接続
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();
    try src.writeAll("SOURCE testpass /OPEN\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok: [8]u8 = undefined;
    _ = try src.read(&ok);

    // 認証なしクライアント
    var cli = try ntripcaster.io.tcpConnectToAddress(addr);
    defer cli.close();
    try cli.writeAll("GET /OPEN HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n");
    ntripcaster.os.sleep(60 * std.time.ns_per_ms);

    var resp: [32]u8 = undefined;
    const n = try cli.read(&resp);
    try std.testing.expect(std.mem.startsWith(u8, resp[0..n], "ICY 200 OK"));
}

// ── 接続数制限 ────────────────────────────────────────────────────────────────

test "connection rejected when max_clients exceeded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    state.config.max_clients = 1; // 上限1
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // 1つ目: SOURCE接続で active_handlers = 1
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();
    try src.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok: [8]u8 = undefined;
    _ = try src.read(&ok); // "OK\r\n"

    // 2つ目: max_clients(1)超過 → "ERROR - Too Many Clients"
    var buf: [64]u8 = undefined;
    const n = try reqResp(
        port,
        "GET / HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "ERROR - Too Many Clients"));
}

test "client rejected when max_clients_per_source exceeded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    state.config.max_clients_per_source = 1; // 上限1
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // ソース接続
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();
    try src.writeAll("SOURCE testpass /OPEN\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok: [8]u8 = undefined;
    _ = try src.read(&ok);

    // クライアント1: ICY 200 OK 受信 → client_count = 1 になる
    var cli1 = try ntripcaster.io.tcpConnectToAddress(addr);
    defer cli1.close();
    try cli1.writeAll("GET /OPEN HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n");
    var icy: [32]u8 = undefined;
    const icy_n = try cli1.read(&icy);
    try std.testing.expect(std.mem.startsWith(u8, icy[0..icy_n], "ICY 200 OK"));

    // client_count が 1 になるまで待つ
    ntripcaster.os.sleep(50 * std.time.ns_per_ms);

    // クライアント2: max_clients_per_source(1)超過 → 503
    var buf: [64]u8 = undefined;
    const n = try reqResp(
        port,
        "GET /OPEN HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.0 503"));
}

test "source rejected when max_sources exceeded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    state.config.max_sources = 1; // 上限1
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // ソース1: OK
    var src1 = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src1.close();
    try src1.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok1: [8]u8 = undefined;
    _ = try src1.read(&ok1);

    // ソース2: max_sources(1)超過 → "ERROR - Too Many Sources"
    var buf: [64]u8 = undefined;
    const n = try reqResp(
        port,
        "SOURCE testpass /OTHER\r\nSource-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "ERROR - Too Many Sources"));
}

// ── NTRIP v2 統合テスト ────────────────────────────────────────────────────────

test "v2: GET / sourcetable returns HTTP/1.1 200 + Ntrip-Version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    var buf: [4096]u8 = undefined;
    const n = try reqResp(
        port,
        "GET / HTTP/1.1\r\nNtrip-Version: Ntrip/2.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    const resp = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "Ntrip-Version: Ntrip/2.0\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Content-Type: gnss/sourcetable; charset=UTF-8\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "ENDSOURCETABLE") != null);
}

test "v2: GET stream returns HTTP/1.1 200 + chunked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // 先にソースを接続
    var src = try ntripcaster.io.tcpConnectToAddress(addr);
    defer src.close();
    try src.writeAll("SOURCE testpass /OPEN\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok: [8]u8 = undefined;
    _ = try src.read(&ok);
    ntripcaster.os.sleep(30 * std.time.ns_per_ms);

    // V2 クライアント接続
    var buf: [512]u8 = undefined;
    const n = try reqResp(
        port,
        "GET /OPEN HTTP/1.1\r\nNtrip-Version: Ntrip/2.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    const resp = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "Transfer-Encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Content-Type: gnss/data\r\n") != null);
}

test "v2: POST source with Basic auth succeeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    // base64("x:testpass") = "eDp0ZXN0cGFzcw=="
    var buf: [256]u8 = undefined;
    const n = try reqResp(
        port,
        "POST /V2MOUNT HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Ntrip-Version: Ntrip/2.0\r\n" ++
            "Source-Agent: NTRIP test/1.0\r\n" ++
            "Authorization: Basic eDp0ZXN0cGFzcw==\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "\r\n",
        &buf,
    );
    const resp = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "Ntrip-Version: Ntrip/2.0\r\n") != null);
}

test "v2: POST source with bad password returns 401" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    // base64("x:wrong") = "eDp3cm9uZw=="
    var buf: [256]u8 = undefined;
    const n = try reqResp(
        port,
        "POST /M HTTP/1.1\r\n" ++
            "Ntrip-Version: Ntrip/2.0\r\n" ++
            "Source-Agent: NTRIP test/1.0\r\n" ++
            "Authorization: Basic eDp3cm9uZw==\r\n" ++
            "\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 401"));
}

test "v2: POST with Expect 100-continue emits 100 then 200" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    var buf: [512]u8 = undefined;
    const n = try reqResp(
        port,
        "POST /CONT HTTP/1.1\r\n" ++
            "Ntrip-Version: Ntrip/2.0\r\n" ++
            "Source-Agent: NTRIP test/1.0\r\n" ++
            "Authorization: Basic eDp0ZXN0cGFzcw==\r\n" ++
            "Expect: 100-continue\r\n" ++
            "\r\n",
        &buf,
    );
    const resp = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 100 Continue\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "HTTP/1.1 200 OK\r\n") != null);
}

test "v1 regression: SOURCE still returns OK after v2 changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    var buf: [64]u8 = undefined;
    const n = try reqResp(
        port,
        "SOURCE testpass /V1MOUNT\r\nSource-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "OK\r\n"));
}

test "v1 regression: GET / sourcetable still returns SOURCETABLE 200 OK" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    var buf: [4096]u8 = undefined;
    const n = try reqResp(
        port,
        "GET / HTTP/1.0\r\nUser-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "SOURCETABLE 200 OK\r\n"));
}

// ── SOURCE takeover (mount reclaim) ──────────────────────────────────────────
// reboot/WiFi 瞬断で残った half-open は、その fd から RTCM が止まった時点で
// caster 側の source idle が伸び続ける。認証済みの再接続は正当な基準局なので、
// idle が SOURCE_TAKEOVER_IDLE_MS を超えていれば旧接続を即 evict して mount を
// 取り返せる（"Mount already in use" backoff ~30-45s の解消）。実 TCP で確認。

const TAKEOVER_MS = ntripcaster.ntrip.source.SOURCE_TAKEOVER_IDLE_MS;

test "SOURCE takeover: authenticated reconnect evicts an idle source, reclaims mount" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // 旧接続: SOURCE で mount を握るが以後データを送らない（half-open 相当）。
    var old = try ntripcaster.io.tcpConnectToAddress(addr);
    defer old.close();
    try old.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok1: [8]u8 = undefined;
    const ok1_n = try old.read(&ok1);
    try std.testing.expectEqualStrings("OK\r\n", ok1[0..ok1_n]);

    // idle が takeover grace を超えるまで待つ（旧接続はデータを送らないので
    // last_data_at_ms は登録時刻のまま伸び続ける）。
    ntripcaster.os.sleep(@as(u64, @intCast(TAKEOVER_MS + 500)) * std.time.ns_per_ms);

    // 新接続: 同 mount へ再接続 → takeover で即 OK が返るはず。
    var new = try ntripcaster.io.tcpConnectToAddress(addr);
    defer new.close();
    try new.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok2: [16]u8 = undefined;
    const ok2_n = try new.read(&ok2);
    try std.testing.expectEqualStrings("OK\r\n", ok2[0..ok2_n]);

    // 旧接続の socket は caster に shutdown され、read は EOF(0) で返るはず。
    var drain: [64]u8 = undefined;
    const old_n = old.read(&drain) catch 0; // reset ならエラー → 同義で evicted
    try std.testing.expectEqual(@as(usize, 0), old_n);
}

test "SOURCE takeover: a live source is NOT evicted (anti-flap)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try makeTestConfig(arena.allocator());
    defer cfg.deinit();

    var state = server_mod.ServerState.init(arena.allocator(), &cfg, "conf");
    state.logger.stderr = false;
    state.config.port = 0;
    defer state.deinit();

    const t = try startServer(&state);
    defer { state.shutdown(); t.join(); }

    const port = boundPort(&state);
    const addr = try ntripcaster.io.Address.parseIp4("127.0.0.1", port);

    // 現役接続: 直前に登録された（idle ≈ 0 << grace）。
    var live = try ntripcaster.io.tcpConnectToAddress(addr);
    defer live.close();
    try live.writeAll("SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n");
    var ok1: [8]u8 = undefined;
    const ok1_n = try live.read(&ok1);
    try std.testing.expectEqualStrings("OK\r\n", ok1[0..ok1_n]);

    // grace 内に別 SOURCE が来ても現役は evict されず、新参が弾かれる。
    var buf: [64]u8 = undefined;
    const n = try reqResp(
        port,
        "SOURCE testpass /RELAY\r\nSource-Agent: NTRIP test/1.0\r\n\r\n",
        &buf,
    );
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "ERROR") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "in use") != null);
}

// ── 仕様準拠の回帰テスト ──────────────────────────────────────────────────────

const RTCM_FRAME: []const u8 = &.{ 0xD3, 0x00, 0x04, 0x43, 0x50, 0x0D, 0x0A, 0x11, 0x22, 0x33 };

const TestServer = struct {
    arena: std.heap.ArenaAllocator,
    cfg: parser.Config,
    state: server_mod.ServerState,
    thread: std.Thread,

    fn start(self: *TestServer, extra_conf: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        const alloc = self.arena.allocator();
        const text = try std.mem.concat(alloc, u8, &.{ "encoder_password testpass\n/RELAY:user1:pass1\n/OPEN\n", extra_conf });
        self.cfg = try parser.parse(alloc, text);
        self.cfg.port = 0;
        self.state = server_mod.ServerState.init(alloc, &self.cfg, "conf");
        self.state.logger.stderr = false;
        self.thread = try startServer(&self.state);
    }

    fn stop(self: *TestServer) void {
        self.state.shutdown();
        self.thread.join();
        self.state.deinit();
        self.cfg.deinit();
        self.arena.deinit();
    }

    /// 接続して `request` を送る。read は 2 秒で打ち切る（失敗時に固まらないため）。
    fn open(self: *TestServer, request: []const u8) !ntripcaster.io.Stream {
        const conn = try ntripcaster.io.tcpConnectToAddress(try ntripcaster.io.Address.parseIp4("127.0.0.1", boundPort(&self.state)));
        ntripcaster.io.setRecvTimeoutMs(conn.handle, 2000);
        try conn.writeAll(request);
        return conn;
    }
};

/// `needle` が現れるまで読み、それまでに受信した全バイトを返す。
fn readUntil(conn: ntripcaster.io.Stream, needle: []const u8, buf: []u8) ![]u8 {
    var len: usize = 0;
    while (len < buf.len) {
        const n = try conn.read(buf[len..]);
        if (n == 0) return error.EndOfStream;
        len += n;
        if (std.mem.indexOf(u8, buf[0..len], needle) != null) return buf[0..len];
    }
    return error.NotFound;
}

const POST_CHUNKED = "POST /OPEN HTTP/1.1\r\nNtrip-Version: Ntrip/2.0\r\nUser-Agent: NTRIP t\r\n" ++
    "Authorization: Basic eDp0ZXN0cGFzcw==\r\nTransfer-Encoding: chunked\r\n\r\n";

test "v2: chunked POST body is de-chunked before relay" {
    var ts: TestServer = undefined;
    try ts.start("");
    defer ts.stop();
    var buf: [512]u8 = undefined;

    const src = try ts.open(POST_CHUNKED);
    defer src.close();
    _ = try readUntil(src, "\r\n\r\n", &buf);

    const cli = try ts.open("GET /OPEN HTTP/1.0\r\nUser-Agent: NTRIP t\r\n\r\n");
    defer cli.close();
    _ = try readUntil(cli, "\r\n\r\n", &buf);
    ntripcaster.os.sleep(50 * std.time.ns_per_ms);

    // フレームを chunk 境界で分断して送る
    try src.writeAll("6\r\n" ++ RTCM_FRAME[0..6] ++ "\r\n4\r\n" ++ RTCM_FRAME[6..] ++ "\r\n");
    const got = try readUntil(cli, RTCM_FRAME[6..], &buf);
    try std.testing.expectEqualSlices(u8, RTCM_FRAME, got);
}

test "client declaring Ntrip/1.0 gets a raw ICY stream, not chunked" {
    var ts: TestServer = undefined;
    try ts.start("");
    defer ts.stop();
    var buf: [512]u8 = undefined;

    const src = try ts.open("SOURCE testpass /OPEN\r\n\r\n");
    defer src.close();
    _ = try readUntil(src, "OK\r\n", &buf);
    const cli = try ts.open("GET /OPEN HTTP/1.0\r\nNtrip-Version: Ntrip/1.0\r\nUser-Agent: NTRIP t\r\n\r\n");
    defer cli.close();
    try std.testing.expectEqualStrings("ICY 200 OK\r\n\r\n", try readUntil(cli, "\r\n\r\n", &buf));
}

test "source bytes arriving with the request header are kept" {
    var ts: TestServer = undefined;
    try ts.start("");
    defer ts.stop();
    var buf: [512]u8 = undefined;

    const src = try ts.open("SOURCE testpass /OPEN\r\nSource-Agent: NTRIP t\r\n\r\n" ++ RTCM_FRAME);
    defer src.close();
    _ = try readUntil(src, "OK\r\n", &buf);

    var waited: u32 = 0;
    while (waited < 100) : (waited += 1) {
        const snap = try ts.state.snapshotSources(ts.arena.allocator());
        if (snap.len == 1 and snap[0].bytes_in == RTCM_FRAME.len) return;
        ntripcaster.os.sleep(10 * std.time.ns_per_ms);
    }
    return error.InitialBytesLost;
}

const FakeVrs = struct {
    calls: u32 = 0,
    is_v2: bool = false,
    initial: [64]u8 = undefined,
    initial_len: usize = 0,

    fn handle(ctx: *anyopaque, stream: ntripcaster.io.Stream, _: ntripcaster.io.Address, is_v2: bool, initial: []const u8) void {
        const self: *FakeVrs = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.is_v2 = is_v2;
        self.initial_len = initial.len;
        @memcpy(self.initial[0..initial.len], initial);
        stream.writeAll("VRS\r\n\r\n") catch {};
    }
    fn matches(_: *anyopaque, mount: []const u8) bool {
        return std.mem.eql(u8, mount, "/VRS");
    }
};

test "VRS mount requires credentials and receives the initial GGA bytes" {
    var ts: TestServer = undefined;
    try ts.start("/VRS:user1:pass1\n");
    defer ts.stop();
    var fake = FakeVrs{};
    ts.state.vrs = .{ .ctx = &fake, .handle_fn = FakeVrs.handle, .matches_fn = FakeVrs.matches };
    var buf: [512]u8 = undefined;

    const bad = try ts.open("GET /VRS HTTP/1.0\r\nUser-Agent: NTRIP t\r\n\r\n");
    defer bad.close();
    try std.testing.expect(std.mem.startsWith(u8, try readUntil(bad, "\r\n\r\n", &buf), "HTTP/1.0 401"));
    try std.testing.expectEqual(@as(u32, 0), fake.calls);

    const good = try ts.open("GET /VRS HTTP/1.1\r\nNtrip-Version: Ntrip/2.0\r\n" ++
        "Authorization: Basic dXNlcjE6cGFzczE=\r\n\r\n$GPGGA,1");
    defer good.close();
    _ = try readUntil(good, "VRS", &buf);
    try std.testing.expectEqual(@as(u32, 1), fake.calls);
    try std.testing.expect(fake.is_v2);
    try std.testing.expectEqualStrings("$GPGGA,1", fake.initial[0..fake.initial_len]);
}

test "client_auth ignore: dummy credentials reach an auth-gated mount" {
    var ts: TestServer = undefined;
    try ts.start("client_auth ignore\n");
    defer ts.stop();
    var buf: [512]u8 = undefined;

    const src = try ts.open("SOURCE testpass /RELAY\r\n\r\n");
    defer src.close();
    _ = try readUntil(src, "OK\r\n", &buf);
    // ダミー "bad:wrong" / ヘッダーなし / 壊れた Authorization のどれでも通る
    for ([_][]const u8{ "Authorization: Basic YmFkOndyb25n\r\n", "", "Authorization: Basic ???\r\n" }) |h| {
        const req = try std.mem.concat(ts.arena.allocator(), u8, &.{ "GET /RELAY HTTP/1.0\r\n", h, "\r\n" });
        const cli = try ts.open(req);
        defer cli.close();
        try std.testing.expect(std.mem.startsWith(u8, try readUntil(cli, "\r\n\r\n", &buf), "ICY 200 OK"));
    }
}
