//! HTTPS-JSON fetch: `std.http.Client` on Linux and WinHTTP on Windows, decoded with
//! `std.json`. pouch deliberately does not wrap HTTP (only one consumer needs it), so this
//! lives in the consumer.

const builtin = @import("builtin");
const std = @import("std");

const io = std.Options.debug_io;

pub const Error = error{ HttpFailed, BadStatus, InvalidJson, OutOfMemory };

/// Cap on a fetched body. The DLC lists smoke fetches are small; this guards against a
/// hostile/looping endpoint streaming an unbounded response into memory.
const max_body_bytes = 8 * 1024 * 1024;

/// GET `url`, returning the raw response body owned by `gpa`. The body is bounded by
/// `max_body_bytes`. Separated from `getJson` so the decode is testable in isolation.
pub fn get(gpa: std.mem.Allocator, url: []const u8) Error![]u8 {
    if (builtin.target.os.tag == .windows) return winhttp.get(gpa, url);

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();

    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    }) catch return error.HttpFailed;

    if (result.status != .ok) return error.BadStatus;
    if (body.writer.end > max_body_bytes) return error.HttpFailed;

    return body.toOwnedSlice() catch error.OutOfMemory;
}

/// The parts of an `https://host/path?query` URL that a request needs.
const UrlParts = struct { host: []const u8, path: []const u8 };

/// Split an `https://` URL into its host and its path with the query. Null for any other
/// scheme, or a URL with no host.
fn splitUrl(url: []const u8) ?UrlParts {
    const scheme = "https://";
    if (!std.ascii.startsWithIgnoreCase(url, scheme)) return null;
    const rest = url[scheme.len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    if (slash == 0) return null;
    return .{ .host = rest[0..slash], .path = if (slash == rest.len) "/" else rest[slash..] };
}

/// Windows' own HTTP stack. Zig's `std.http` resolves a host name through code that reads
/// the system directory from an undocumented process structure, which Wine does not fill:
/// under Proton the first request crashed the game. WinHTTP also brings the system's
/// certificate store and proxy settings.
const winhttp = struct {
    const HINTERNET = *anyopaque;
    const access_type_default_proxy: u32 = 0;
    const flag_secure: u32 = 0x0080_0000;
    const query_status_code: u32 = 19;
    const query_flag_number: u32 = 0x2000_0000;
    const https_port: u16 = 443;

    extern "winhttp" fn WinHttpOpen(agent: ?[*:0]const u16, access: u32, proxy: ?[*:0]const u16, bypass: ?[*:0]const u16, flags: u32) callconv(.winapi) ?HINTERNET;
    extern "winhttp" fn WinHttpConnect(session: HINTERNET, server: [*:0]const u16, port: u16, reserved: u32) callconv(.winapi) ?HINTERNET;
    extern "winhttp" fn WinHttpOpenRequest(connection: HINTERNET, verb: ?[*:0]const u16, object: ?[*:0]const u16, version: ?[*:0]const u16, referrer: ?[*:0]const u16, accept_types: ?*const ?[*:0]const u16, flags: u32) callconv(.winapi) ?HINTERNET;
    extern "winhttp" fn WinHttpSendRequest(request: HINTERNET, headers: ?[*]const u16, headers_len: u32, optional: ?*anyopaque, optional_len: u32, total_len: u32, context: usize) callconv(.winapi) i32;
    extern "winhttp" fn WinHttpReceiveResponse(request: HINTERNET, reserved: ?*anyopaque) callconv(.winapi) i32;
    extern "winhttp" fn WinHttpQueryHeaders(request: HINTERNET, info_level: u32, name: ?[*:0]const u16, buffer: ?*anyopaque, buffer_len: *u32, index: ?*u32) callconv(.winapi) i32;
    extern "winhttp" fn WinHttpReadData(request: HINTERNET, buffer: [*]u8, to_read: u32, read: *u32) callconv(.winapi) i32;
    extern "winhttp" fn WinHttpCloseHandle(handle: HINTERNET) callconv(.winapi) i32;

    fn get(gpa: std.mem.Allocator, url: []const u8) Error![]u8 {
        const parts = splitUrl(url) orelse return error.HttpFailed;
        const host = std.unicode.utf8ToUtf16LeAllocZ(gpa, parts.host) catch return error.HttpFailed;
        defer gpa.free(host);
        const path = std.unicode.utf8ToUtf16LeAllocZ(gpa, parts.path) catch return error.HttpFailed;
        defer gpa.free(path);

        const session = WinHttpOpen(std.unicode.utf8ToUtf16LeStringLiteral("smoke"), access_type_default_proxy, null, null, 0) orelse
            return error.HttpFailed;
        defer _ = WinHttpCloseHandle(session);
        const connection = WinHttpConnect(session, host, https_port, 0) orelse return error.HttpFailed;
        defer _ = WinHttpCloseHandle(connection);
        const request = WinHttpOpenRequest(connection, null, path, null, null, null, flag_secure) orelse
            return error.HttpFailed;
        defer _ = WinHttpCloseHandle(request);

        if (WinHttpSendRequest(request, null, 0, null, 0, 0, 0) == 0) return error.HttpFailed;
        if (WinHttpReceiveResponse(request, null) == 0) return error.HttpFailed;

        var status: u32 = 0;
        var status_len: u32 = @sizeOf(u32);
        if (WinHttpQueryHeaders(request, query_status_code | query_flag_number, null, &status, &status_len, null) == 0) {
            return error.HttpFailed;
        }
        if (status != 200) return error.BadStatus;

        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(gpa);
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            var read: u32 = 0;
            if (WinHttpReadData(request, &chunk, chunk.len, &read) == 0) return error.HttpFailed;
            if (read == 0) break;
            if (body.items.len + read > max_body_bytes) return error.HttpFailed;
            body.appendSlice(gpa, chunk[0..read]) catch return error.OutOfMemory;
        }
        return body.toOwnedSlice(gpa) catch error.OutOfMemory;
    }
};

/// GET `url` and parse the response body as JSON into `T`. The returned `Parsed(T)` owns
/// its allocations; the caller deinits it. Unknown fields are ignored so Steam/GitHub
/// adding response keys never breaks decoding.
pub fn getJson(T: type, gpa: std.mem.Allocator, url: []const u8) Error!std.json.Parsed(T) {
    const body = try get(gpa, url);
    defer gpa.free(body);
    return decode(T, gpa, body);
}

/// Parse `body` as JSON into `T`. The decode half of `getJson`, factored out so callers
/// can test it against fixtures without live HTTP.
pub fn decode(T: type, gpa: std.mem.Allocator, body: []const u8) Error!std.json.Parsed(T) {
    // `alloc_always` so the returned `Parsed` arena owns every string — `getJson` frees `body`.
    return std.json.parseFromSlice(T, gpa, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
}

// ─── tests ──────────────────────────────────────────────────────────────────
// Live HTTP can't be exercised deterministically; the decode path is what's tested here.

test "splitUrl takes the host and the path with its query from an https URL" {
    const parts = splitUrl("https://store.steampowered.com/dlc/480/ajaxgetdlclist?cc=us").?;
    try std.testing.expectEqualStrings("store.steampowered.com", parts.host);
    try std.testing.expectEqualStrings("/dlc/480/ajaxgetdlclist?cc=us", parts.path);
    try std.testing.expectEqualStrings("/", splitUrl("https://example.com").?.path);
    try std.testing.expectEqual(@as(?UrlParts, null), splitUrl("http://example.com/x"));
    try std.testing.expectEqual(@as(?UrlParts, null), splitUrl("https:///x"));
}

test "decode parses a typed JSON body and ignores unknown fields" {
    const Resp = struct { success: u32 = 0, note: []const u8 = "" };
    const parsed = try decode(Resp, std.testing.allocator,
        \\{ "success": 1, "note": "ok", "unexpected": [1,2,3] }
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 1), parsed.value.success);
    try std.testing.expectEqualStrings("ok", parsed.value.note);
}

test "decode surfaces malformed JSON as InvalidJson" {
    const Resp = struct { success: u32 = 0 };
    try std.testing.expectError(error.InvalidJson, decode(Resp, std.testing.allocator, "{ not json"));
}
