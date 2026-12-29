//! server.zig — TCP リスナー・接続振り分け・サーバー状態管理
//!
//! 原典 connection.c の handle_connection() / get_connection() を Zig で再設計。
//! 1接続1スレッドモデル（Phase 2）。Phase 3以降でio_uring非同期化予定。

const std = @import("std");
const io = @import("io.zig");
const os = @import("os.zig");
const parser = @import("config/parser.zig");
const auth = @import("auth/basic.zig");
const protocol = @import("ntrip/protocol.zig");
const relay = @import("relay/engine.zig");
const log_mod = @import("log.zig");
const sourcetable_mod = @import("ntrip/sourcetable.zig");
const source_mod = @import("ntrip/source.zig");
const client_mod = @import("ntrip/client.zig");

/// Source struct lives in `ntrip/source.zig`. Re-exported here for callers
/// that historically referenced `server.Source`.
pub const Source = source_mod.Source;
pub const Client = client_mod.Client;

// ── VRS dispatch ──────────────────────────────────────────────────────────────
//
// VRS mountpoint は通常の clientLoop (RingBuffer fanout) と異なり、rover ごとの
// 双方向 TCP + GGA 受信 + 仮想 1005 注入を行う。fkp/vrs.zig がそのロジックを
// 持つが、server.zig が fkp/vrs.zig を直接 import すると循環依存 (vrs.zig →
// server.zig) になるので、main.zig が VrsHandler を ServerState に差し込む形に
// する。
pub const VrsHandler = struct {
    ctx: *anyopaque,
    /// 認証は呼び出し側 (client.zig) が済ませてから呼ぶ。
    /// `initial`: リクエストヘッダと同じ read で届いた後続バイト (GGA など)。
    handle_fn: *const fn (ctx: *anyopaque, stream: io.Stream, peer: io.Address, is_v2: bool, initial: []const u8) void,
    matches_fn: *const fn (ctx: *anyopaque, mount: []const u8) bool,
};

// ── ServerState ───────────────────────────────────────────────────────────────

/// 観測専用の Source スナップショット。Mutex 越しに owned コピーを返すための型。
pub const SourceSnapshot = struct {
    mount: []const u8,
    peer_addr: io.Address,
    rtcm_detected: bool,
    client_count: u32,
    bytes_in: u64,
    started_at_ms: i64,
    last_data_at_ms: i64,
    /// (msg_type, count) の配列。アロケータで確保した owned slice。
    msg_types: []MsgTypeCount,
    /// RTCM3 1005/1006 から取得した基準局座標。未受信なら null
    station: ?StationSnapshot,

    pub const MsgTypeCount = struct { msg_type: u16, count: u32 };
    pub const StationSnapshot = struct {
        ref_station_id: u16,
        lat_deg: f64,
        lon_deg: f64,
        antenna_height_m: f64,
    };

    pub fn deinit(self: *SourceSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.mount);
        alloc.free(self.msg_types);
    }
};

/// 観測専用の Client スナップショット。
pub const ClientSnapshot = struct {
    id: u64,
    mount: []const u8,
    peer_addr: io.Address,
    bytes_out: u64,
    started_at_ms: i64,

    pub fn deinit(self: *ClientSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.mount);
    }
};

/// サーバー全体の状態。全スレッドが *ServerState を共有する。
pub const ServerState = struct {
    config: *parser.Config,
    sources: std.StringHashMap(*Source),
    source_lock: os.Mutex,
    clients: std.AutoHashMap(u64, *Client),
    /// clients マップと next_client_id_value を保護する Mutex
    client_lock: os.Mutex,
    /// 採番済みクライアント ID（client_lock で保護）
    next_client_id_value: u64,
    alloc: std.mem.Allocator,
    logger: log_mod.Logger,
    /// sourcetable.dat を探すディレクトリ
    conf_dir: []const u8,
    /// ヒープ上の TCP リスナー（shutdown() で deinit + free する）。
    /// backend 差は io.Listener が吸収 (posix: std.net.Server / lwip: lwip fd)。
    listener: ?*io.Listener,
    /// サーバーが listen() に入ったことを通知するイベント
    started_event: os.ResetEvent,
    /// 実際にバインドされたアドレス（started_event.wait() 後に読める）
    listen_address: io.Address,
    /// 接続中ハンドラースレッド数（deinit() 内でゼロを待機する）
    active_handlers: std.atomic.Value(u32),
    /// VRS dispatch (main.zig が VrsRuntime 作成後に差し込む)
    vrs: ?VrsHandler,

    pub fn init(
        alloc: std.mem.Allocator,
        config: *parser.Config,
        conf_dir: []const u8,
    ) ServerState {
        return .{
            .config = config,
            .sources = std.StringHashMap(*Source).init(alloc),
            .source_lock = .{},
            .clients = std.AutoHashMap(u64, *Client).init(alloc),
            .client_lock = .{},
            .next_client_id_value = 1,
            .alloc = alloc,
            .logger = .{ .stderr = true },
            .conf_dir = conf_dir,
            .listener = null,
            .started_event = .{},
            .listen_address = undefined,
            .active_handlers = std.atomic.Value(u32).init(0),
            .vrs = null,
        };
    }

    pub fn deinit(self: *ServerState) void {
        self.shutdown();
        // ハンドラースレッドが全て終了するまで待機（最大2秒）
        var waited: u32 = 0;
        while (self.active_handlers.load(.seq_cst) > 0 and waited < 200) : (waited += 1) {
            os.sleep(10 * std.time.ns_per_ms);
        }
        {
            self.source_lock.lock();
            defer self.source_lock.unlock();
            var it = self.sources.valueIterator();
            while (it.next()) |src| src.*.destroy();
            self.sources.deinit();
        }
        {
            self.client_lock.lock();
            defer self.client_lock.unlock();
            // ハンドラーが全て終了している前提だが、リーク防止に念のため。
            var it = self.clients.valueIterator();
            while (it.next()) |c| c.*.destroy();
            self.clients.deinit();
        }
    }

    /// TCP リスナーを閉じる。accept() ループはエラーを受け取り終了する。
    ///
    /// Linux では close(fd) しても別スレッドの accept() が起床しないため、
    /// shutdown(SHUT_RDWR) を先に呼び accept() に EINVAL を返させる。
    pub fn shutdown(self: *ServerState) void {
        if (self.listener) |l| {
            // shutdown() でブロック中の accept() を起床させてから deinit()
            l.shutdownAccept();
            l.deinit();
            self.alloc.destroy(l);
            self.listener = null;
        }
    }

    // ── Source レジストリ ────────────────────────────────────────────────

    pub fn registerSource(self: *ServerState, src: *Source) !void {
        self.source_lock.lock();
        defer self.source_lock.unlock();
        const result = try self.sources.getOrPut(src.mount);
        if (result.found_existing) return error.MountAlreadyInUse;
        result.value_ptr.* = src;
    }

    pub fn unregisterSource(self: *ServerState, mount: []const u8) void {
        self.source_lock.lock();
        defer self.source_lock.unlock();
        _ = self.sources.remove(mount);
    }

    /// `mount` のエントリが `src` と一致するときだけ map から外す。
    /// handleSource の defer から呼ぶ用途。caster 側回線瞬断 →
    /// 新 SOURCE が evict 経由で既に同 mount を登録した場合、旧スレッドの
    /// defer が新エントリを誤って削除しないようにする保護。
    pub fn unregisterSourceIfSame(self: *ServerState, mount: []const u8, src: *Source) void {
        self.source_lock.lock();
        defer self.source_lock.unlock();
        if (self.sources.get(mount)) |current| {
            if (current == src) _ = self.sources.remove(mount);
        }
    }

    /// `mount` に旧 source が居て last_data_at_ms > `max_idle_ms` 前なら、
    /// fd を shutdown して即 unregister する。新 SOURCE が同 mount を
    /// 取れるようにするためのもの。caller (handleSource) は registerSource
    /// 前に呼ぶ。
    /// 戻り値: true=evict した、false=evict しなかった (新しい / 存在しない)
    pub fn evictStaleSource(self: *ServerState, mount: []const u8, max_idle_ms: i64) bool {
        self.source_lock.lock();
        defer self.source_lock.unlock();

        const old = self.sources.get(mount) orelse return false;

        old.msg_lock.lock();
        const last_data = old.last_data_at_ms;
        old.msg_lock.unlock();
        const now = os.milliTimestamp();
        if (now - last_data <= max_idle_ms) return false;

        // 旧 source を kill: 協調シャットダウン (active=false) +
        // socket 強制 shutdown (read() が即エラーで戻る)
        old.active.store(false, .seq_cst);
        const fd = old.stream_handle.load(.seq_cst);
        if (fd >= 0) io.shutdownHandle(fd);
        _ = self.sources.remove(mount);
        // 旧 source struct は handleSource の defer が destroy する。
        // ここでは触らない。
        return true;
    }

    pub fn getSource(self: *ServerState, mount: []const u8) ?*Source {
        self.source_lock.lock();
        defer self.source_lock.unlock();
        return self.sources.get(mount);
    }

    /// 現在登録中のソース数を返す（スレッドセーフ）。
    pub fn sourceCount(self: *ServerState) u32 {
        self.source_lock.lock();
        defer self.source_lock.unlock();
        return @intCast(self.sources.count());
    }

    // ── Client レジストリ ────────────────────────────────────────────────

    /// 新規クライアント ID を採番する（1 から開始の単調増加）。
    pub fn nextClientId(self: *ServerState) u64 {
        self.client_lock.lock();
        defer self.client_lock.unlock();
        const id = self.next_client_id_value;
        self.next_client_id_value +%= 1;
        return id;
    }

    pub fn registerClient(self: *ServerState, c: *Client) !void {
        self.client_lock.lock();
        defer self.client_lock.unlock();
        try self.clients.put(c.id, c);
    }

    pub fn unregisterClient(self: *ServerState, id: u64) void {
        self.client_lock.lock();
        defer self.client_lock.unlock();
        _ = self.clients.remove(id);
    }

    pub fn clientCount(self: *ServerState) u32 {
        self.client_lock.lock();
        defer self.client_lock.unlock();
        return @intCast(self.clients.count());
    }

    // ── Snapshot API（admin / 観測用） ──────────────────────────────────

    /// 全ソースの owned スナップショットを返す。caller は要素ごとに deinit() を呼ぶ。
    pub fn snapshotSources(self: *ServerState, alloc: std.mem.Allocator) ![]SourceSnapshot {
        self.source_lock.lock();
        defer self.source_lock.unlock();

        var out = try alloc.alloc(SourceSnapshot, self.sources.count());
        errdefer alloc.free(out);

        var i: usize = 0;
        var it = self.sources.valueIterator();
        while (it.next()) |src_pp| : (i += 1) {
            const src = src_pp.*;

            // msg_types / bytes_in / last_data_at_ms を msg_lock 越しに owned コピー
            src.msg_lock.lock();
            const mt_count = src.msg_types.count();
            const mt_buf = try alloc.alloc(SourceSnapshot.MsgTypeCount, mt_count);
            var j: usize = 0;
            var mt_it = src.msg_types.iterator();
            while (mt_it.next()) |kv| : (j += 1) {
                mt_buf[j] = .{ .msg_type = kv.key_ptr.*, .count = kv.value_ptr.* };
            }
            const bytes_in_snap = src.bytes_in;
            const last_data_at_snap = src.last_data_at_ms;
            const station_snap: ?SourceSnapshot.StationSnapshot =
                if (src.station) |sc| .{
                    .ref_station_id = sc.ref_station_id,
                    .lat_deg = sc.lat_deg,
                    .lon_deg = sc.lon_deg,
                    .antenna_height_m = sc.antenna_height_m,
                } else null;
            src.msg_lock.unlock();

            out[i] = .{
                .mount = try alloc.dupe(u8, src.mount),
                .peer_addr = src.peer_addr,
                .rtcm_detected = src.rtcm_detected,
                .client_count = src.client_count.load(.seq_cst),
                .bytes_in = bytes_in_snap,
                .started_at_ms = src.started_at_ms,
                .last_data_at_ms = last_data_at_snap,
                .msg_types = mt_buf,
                .station = station_snap,
            };
        }
        return out;
    }

    /// 全クライアントの owned スナップショットを返す。caller は要素ごとに deinit() を呼ぶ。
    pub fn snapshotClients(self: *ServerState, alloc: std.mem.Allocator) ![]ClientSnapshot {
        self.client_lock.lock();
        defer self.client_lock.unlock();

        var out = try alloc.alloc(ClientSnapshot, self.clients.count());
        errdefer alloc.free(out);

        var i: usize = 0;
        var it = self.clients.valueIterator();
        while (it.next()) |c_pp| : (i += 1) {
            const c = c_pp.*;

            c.stat_lock.lock();
            const bytes_out_snap = c.bytes_out;
            c.stat_lock.unlock();

            out[i] = .{
                .id = c.id,
                .mount = try alloc.dupe(u8, c.mount),
                .peer_addr = c.peer_addr,
                .bytes_out = bytes_out_snap,
                .started_at_ms = c.started_at_ms,
            };
        }
        return out;
    }
};

// ── 接続ディスパッチ ──────────────────────────────────────────────────────────

const ConnArgs = struct {
    stream: io.Stream,
    state: *ServerState,
    peer_addr: io.Address,
};

const HeaderRead = struct {
    /// 空行までのリクエストヘッダ（終端の空行を含む）
    header: []const u8,
    /// 同じ read で届いてしまった body の先頭部分。捨てると最初の RTCM フレーム /
    /// GGA が欠けるので、ハンドラへ引き渡すこと。
    rest: []const u8,
};

fn readHeader(stream: io.Stream, buf: []u8) !HeaderRead {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try stream.read(buf[total..]);
        if (n == 0) return error.ConnectionClosed;
        total += n;
        const crlf = if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n")) |p| p + 4 else total + 1;
        const lf = if (std.mem.indexOf(u8, buf[0..total], "\n\n")) |p| p + 2 else total + 1;
        // body (バイナリ) 中の "\n\n" 等を拾わないよう、先に現れた方を終端とする
        const end = @min(crlf, lf);
        if (end <= total) return .{ .header = buf[0..end], .rest = buf[end..total] };
    }
    return error.HeaderTooLarge;
}

fn sendBadRequest(stream: io.Stream) void {
    stream.writeAll("HTTP/1.0 400 Bad Request\r\n\r\n") catch {};
}

fn sendSourcetableResponse(stream: io.Stream, state: *ServerState, is_v2: bool, keep_alive: bool) void {
    var arena = std.heap.ArenaAllocator.init(state.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // CAS / NET 行を config から組み立てる（旧 sourcetable.dat の置き換え）
    const cfg = state.config;
    const caster_host = if (cfg.caster_host.len > 0) cfg.caster_host else cfg.server_name;
    const caster_info = sourcetable_mod.CasterInfo{
        .host = caster_host,
        .port = cfg.port,
        .identifier = cfg.caster_identifier,
        .operator = cfg.caster_operator,
        .nmea = cfg.caster_nmea,
        .country = cfg.caster_country,
        .latitude = cfg.caster_latitude,
        .longitude = cfg.caster_longitude,
        .fallback_host = cfg.caster_fallback_host,
        .fallback_port = cfg.caster_fallback_port,
        .misc = cfg.caster_misc,
    };
    const network_info: ?sourcetable_mod.NetworkInfo = if (cfg.network_identifier.len > 0) .{
        .identifier = cfg.network_identifier,
        .operator = cfg.network_operator,
        .auth = cfg.network_auth,
        .fee = cfg.network_fee,
        .web_net = cfg.network_web_net,
        .web_str = cfg.network_web_str,
        .web_reg = cfg.network_web_reg,
        .misc = cfg.network_misc,
    } else null;

    const body = sourcetable_mod.buildCasterHeader(alloc, caster_info, network_info) catch {
        sendBadRequest(stream);
        return;
    };

    // 接続中ソースの SourceEntry を収集（source_lock → msg_lock 順でロック）
    var entries = std.ArrayList(sourcetable_mod.SourceEntry).empty;
    {
        state.source_lock.lock();
        defer state.source_lock.unlock();
        var it = state.sources.valueIterator();
        while (it.next()) |src_ptr| {
            const src = src_ptr.*;
            const fmt: []const u8 = if (src.rtcm_detected) "RTCM 3.2" else "";

            // format_details: "{msg_type}({count}),..." 形式
            var details = std.ArrayList(u8).empty;
            {
                src.msg_lock.lock();
                defer src.msg_lock.unlock();
                var mt_it = src.msg_types.iterator();
                var first = true;
                while (mt_it.next()) |kv| {
                    if (!first) details.append(alloc, ',') catch {};
                    first = false;
                    const part = std.fmt.allocPrint(
                        alloc,
                        "{d}({d})",
                        .{ kv.key_ptr.*, kv.value_ptr.* },
                    ) catch continue;
                    details.appendSlice(alloc, part) catch {};
                }
            }

            src.msg_lock.lock();
            const station = src.station;
            src.msg_lock.unlock();

            entries.append(alloc, .{
                .mount = src.mount,
                .format = fmt,
                .format_details = details.items,
                .position = if (station) |st| .{ .lat_deg = st.lat_deg, .lon_deg = st.lon_deg } else null,
                .auth_required = auth.clientAuthRequired(cfg, src.mount),
            }) catch {};
        }
    }

    const resp = if (is_v2)
        sourcetable_mod.buildResponseV2(alloc, body, state.config.server_name, entries.items, keep_alive) catch {
            sendBadRequest(stream);
            return;
        }
    else
        sourcetable_mod.buildResponse(alloc, body, state.config.server_name, entries.items) catch {
            sendBadRequest(stream);
            return;
        };

    stream.writeAll(resp) catch {};
}

/// SO_RCVTIMEO を設定する（keep-alive アイドル時間の上限）。backend 差は
/// io.setRecvTimeout が吸収する (posix: setsockopt / lwip: lwip_setsockopt)。
fn setKeepAliveTimeout(stream: io.Stream, secs: u32) void {
    io.setRecvTimeoutMs(stream.handle, secs * 1000);
}

/// V2 client-side keep-alive の上限（1 コネクション内のリクエスト最大数とアイドル秒数）。
const MAX_REQUESTS_PER_CONN: u32 = 20;
const KEEP_ALIVE_IDLE_SECS: u32 = 30;
/// 最初のリクエストヘッダを読み切るまでの上限秒数（slowloris 対策）。
/// NTRIP クライアントは接続直後にリクエスト行を送るので十分に余裕のある値。
/// ストリーミング（source/client）へ移行する直前に 0=無制限へ戻す。
const HEADER_READ_TIMEOUT_SECS: u32 = 15;

fn handleConnection(args: ConnArgs) void {
    _ = args.state.active_handlers.fetchAdd(1, .seq_cst);
    defer _ = args.state.active_handlers.fetchSub(1, .seq_cst);
    defer args.stream.close();

    // 接続数上限チェック
    if (args.state.active_handlers.load(.seq_cst) > args.state.config.max_clients) {
        args.stream.writeAll("ERROR - Too Many Clients\r\n") catch {};
        args.state.logger.warn("connection rejected: max_clients ({d}) exceeded", .{args.state.config.max_clients});
        return;
    }

    var request_count: u32 = 0;
    while (request_count < MAX_REQUESTS_PER_CONN) : (request_count += 1) {
        // 最初のヘッダ読みに上限を課す（slowloris 対策。1 バイトずつ送って
        // ハンドラを握り続け max_clients を枯渇させる攻撃を防ぐ）。
        // 2 回目以降は keep-alive idle 上限へ切り替える（DOS 対策）。
        if (request_count == 0) {
            setKeepAliveTimeout(args.stream, HEADER_READ_TIMEOUT_SECS);
        } else if (request_count == 1) {
            setKeepAliveTimeout(args.stream, KEEP_ALIVE_IDLE_SECS);
        }

        var header_buf: [4096]u8 = undefined;
        const head = readHeader(args.stream, &header_buf) catch {
            if (request_count == 0) sendBadRequest(args.stream);
            return;
        };
        const req = protocol.parseRequest(head.header);
        switch (req) {
            .source_login => |sl| {
                // source は長時間ストリーミング — keep-alive 非対応、即終了。
                // ヘッダ用タイムアウトを解除（0=無制限）してから引き渡す。
                setKeepAliveTimeout(args.stream, 0);
                source_mod.handleSource(args.stream, args.state, sl, args.peer_addr, head.rest);
                return;
            },
            .client_get => |cg| {
                // データストリームも長時間 — keep-alive 非対応、即終了。
                // ヘッダ用タイムアウトを解除（0=無制限）してから引き渡す。
                setKeepAliveTimeout(args.stream, 0);
                client_mod.handleClient(args.stream, args.state, cg, args.peer_addr, head.rest);
                return;
            },
            .sourcetable_get => |sg| {
                sendSourcetableResponse(args.stream, args.state, sg.is_v2, sg.keep_alive);
                // V1 / V2 で keep-alive 指定なしなら終了
                if (!sg.is_v2 or !sg.keep_alive) return;
                // V2 + keep-alive: 次リクエストを待つためループ継続
            },
            .invalid => {
                sendBadRequest(args.stream);
                return;
            },
        }
    }
}

// ── 公開 API ──────────────────────────────────────────────────────────────────

/// TCP リスナーを起動して接続を受け付けるメインループ。
/// state.shutdown() を呼ぶとループを抜ける。
pub fn listen(state: *ServerState) !void {
    const listener_ptr = try state.alloc.create(io.Listener);
    errdefer state.alloc.destroy(listener_ptr);

    listener_ptr.* = try io.Listener.bind("0.0.0.0", state.config.port);
    state.listen_address = listener_ptr.listenAddress();
    state.listener = listener_ptr;
    state.started_event.set(); // listen 準備完了を通知

    state.logger.info(
        "NtripCaster 0.2.0 listening on port {d}",
        .{state.config.port},
    );

    while (true) {
        const conn = listener_ptr.accept() catch |err| {
            state.logger.info("accept() stopped: {}", .{err});
            break;
        };

        const args = ConnArgs{
            .stream = conn.stream,
            .state = state,
            .peer_addr = conn.address,
        };

        // Backend-sized handler stack (os.conn_stack_size): 32 KiB on lwip, the
        // large std.Thread default on posix. A handler holds header_buf[4096]
        // and (while streaming) clientLoop's buf[CHUNK_SIZE=4096] simultaneously
        // plus the std.fmt / lwip-send chain; 16 KiB overflowed on real inbound
        // connections. The desktop default (MiB thread stacks) had hidden this.
        const thread = os.Thread.spawn(.{ .stack_size = os.conn_stack_size }, handleConnection, .{args}) catch |err| {
            state.logger.warn("Thread.spawn failed: {}", .{err});
            conn.stream.close();
            continue;
        };
        thread.detach();
    }
}
