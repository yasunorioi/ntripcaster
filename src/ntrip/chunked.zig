//! ntrip/chunked.zig — HTTP/1.1 "Transfer-Encoding: chunked" のストリーミングデコーダ
//!
//! NTRIP v2 の POST source が送る chunked body から RTCM 本体だけを取り出す。
//! read() の境界は chunk の境界と無関係なので、状態を持ち越して逐次処理する。
//! 出力は必ず入力以下の長さになるため、入力バッファ上で in-place に詰める。
//!
//! 寛容性: chunked を宣言しながら生 RTCM を流す pusher が居るため、body の
//! 先頭 1 バイトが 16 進数字でなければ (RTCM3 は 0xD3) 以降を素通しする。

const std = @import("std");

pub const Decoder = struct {
    state: State = .start,
    /// 現在の chunk の残りバイト数（size 行の解析中は累積値）
    remaining: u32 = 0,

    const State = enum { start, size_first, size, ext, size_lf, data, data_cr, data_lf, trailer, trailer_line, done, raw };

    /// 1 chunk の上限。壊れた size 行で同期を失ったまま読み続けるのを防ぐ。
    const MAX_CHUNK: u32 = 1 << 24;

    /// `buf` を in-place でデコードし、本体部分のスライスを返す。
    /// 形式違反は error.InvalidChunk（同期を回復できないので切断すること）。
    pub fn decode(self: *Decoder, buf: []u8) error{InvalidChunk}![]u8 {
        var out: usize = 0;
        var i: usize = 0;
        while (i < buf.len) {
            const b = buf[i];
            switch (self.state) {
                .start => {
                    if (!std.ascii.isHex(b)) {
                        self.state = .raw;
                        continue;
                    }
                    self.remaining = 0;
                    self.state = .size;
                    continue;
                },
                .raw => {
                    std.mem.copyForwards(u8, buf[out..], buf[i..]);
                    return buf[0 .. out + buf.len - i];
                },
                .size => switch (b) {
                    '\r' => self.state = .size_lf,
                    ';', ' ', '\t' => self.state = .ext,
                    else => {
                        const d = std.fmt.charToDigit(b, 16) catch return error.InvalidChunk;
                        self.remaining = self.remaining * 16 + d;
                        if (self.remaining > MAX_CHUNK) return error.InvalidChunk;
                    },
                },
                .ext => if (b == '\r') {
                    self.state = .size_lf;
                },
                .size_lf => {
                    if (b != '\n') return error.InvalidChunk;
                    self.state = if (self.remaining == 0) .trailer else .data;
                },
                .data => {
                    const n = @min(self.remaining, buf.len - i);
                    std.mem.copyForwards(u8, buf[out .. out + n], buf[i .. i + n]);
                    out += n;
                    i += n;
                    self.remaining -= @intCast(n);
                    if (self.remaining == 0) self.state = .data_cr;
                    continue;
                },
                .data_cr => {
                    if (b != '\r') return error.InvalidChunk;
                    self.state = .data_lf;
                },
                .data_lf => {
                    if (b != '\n') return error.InvalidChunk;
                    self.state = .size_first;
                },
                .size_first => {
                    // size 行には最低 1 桁必要
                    if (!std.ascii.isHex(b)) return error.InvalidChunk;
                    self.remaining = 0;
                    self.state = .size;
                    continue;
                },
                // 終端 chunk の後: 空行が来るまで trailer 行を読み飛ばす
                .trailer => switch (b) {
                    '\r' => {},
                    '\n' => self.state = .done,
                    else => self.state = .trailer_line,
                },
                .trailer_line => if (b == '\n') {
                    self.state = .trailer;
                },
                .done => break,
            }
            i += 1;
        }
        return buf[0..out];
    }

    /// 終端 chunk (size 0) まで受信し終えたか
    pub fn finished(self: *const Decoder) bool {
        return self.state == .done;
    }
};

// ── テスト ─────────────────────────────────────────────────────────────────

/// `input` を `step` バイトずつ別々の read として与え、出力を連結する。
fn decodeInSteps(d: *Decoder, input: []const u8, step: usize, out: []u8) ![]u8 {
    var len: usize = 0;
    var pos: usize = 0;
    while (pos < input.len) {
        var tmp: [64]u8 = undefined;
        const n = @min(step, input.len - pos);
        @memcpy(tmp[0..n], input[pos .. pos + n]);
        const got = try d.decode(tmp[0..n]);
        @memcpy(out[len .. len + got.len], got);
        len += got.len;
        pos += n;
    }
    return out[0..len];
}

test "chunked: every read split yields the same payload" {
    const input = "4\r\n\xD3\r\n\x01\r\nA;ext=1\r\n0123456789\r\n0\r\nX-T: 1\r\n\r\n";
    for (1..input.len + 1) |step| {
        var d = Decoder{};
        var out: [64]u8 = undefined;
        const got = try decodeInSteps(&d, input, step, &out);
        try std.testing.expectEqualSlices(u8, "\xD3\r\n\x010123456789", got);
        try std.testing.expect(d.finished());
    }
}

test "chunked: raw RTCM despite the header passes through" {
    const input = "\xD3\x00\x04\xAA0\r\nxyz";
    for (1..input.len + 1) |step| {
        var d = Decoder{};
        var out: [64]u8 = undefined;
        try std.testing.expectEqualSlices(u8, input, try decodeInSteps(&d, input, step, &out));
    }
}

test "chunked: malformed framing is an error" {
    for ([_][]const u8{ "2\r\nabcd\r\n", "1\r\na\r\n\xD3", "4zz\r\n", "FFFFFFFFFF\r\n" }) |bad| {
        var d = Decoder{};
        var out: [64]u8 = undefined;
        try std.testing.expectError(error.InvalidChunk, decodeInSteps(&d, bad, bad.len, &out));
    }
}
