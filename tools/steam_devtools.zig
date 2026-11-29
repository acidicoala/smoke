//! Change a game's launch option or Steam Play tool on a running Steam client, through the
//! Chromium DevTools port of Steam's UI. The calls are the ones that the game's Properties
//! dialog makes, so Steam changes its own config and writes the file itself.

const std = @import("std");
const Io = std.Io;

/// Steam's default DevTools port (its `-devtools-port` argument changes it).
pub const default_port: u16 = 8080;
/// Steam opens the DevTools port only when this file is in its folder at start-up.
pub const marker_file = ".cef-enable-remote-debugging";

const host = "127.0.0.1";
const max_response_bytes = 16 * 1024 * 1024;
const request_id = 1;

/// The values that the game's Properties dialog shows.
pub const AppDetails = struct {
    launch_options: []const u8,
    /// The tool Steam uses, forced or not.
    compat_tool: []const u8,
    compat_tool_forced: ?bool,
};

/// A WebSocket connection to Steam's `SharedJSContext`, the page that holds `SteamClient`.
pub const Session = struct {
    arena: std.mem.Allocator,
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    /// The message of the last JavaScript exception or protocol error.
    last_error: []const u8 = "",

    pub fn close(s: *Session) void {
        s.stream.close(s.io);
    }

    pub fn setLaunchOptions(s: *Session, app_id: u32, options: []const u8) !void {
        _ = try s.evaluate(try s.arena.print("SteamClient.Apps.SetAppLaunchOptions({d}, {f})", .{ app_id, std.json.fmt(options, .{}) }));
    }

    /// `tool` is a Steam Play tool name such as `proton-stable`; an empty name removes the
    /// forced tool.
    pub fn setCompatTool(s: *Session, app_id: u32, tool: []const u8) !void {
        _ = try s.evaluate(try s.arena.print("SteamClient.Apps.SpecifyCompatTool({d}, {f})", .{ app_id, std.json.fmt(tool, .{}) }));
    }

    pub fn details(s: *Session, app_id: u32) !AppDetails {
        const value = try s.evaluate(try s.arena.print(
            \\new Promise((resolve, reject) => {{
            \\  const t = setTimeout(() => reject(new Error("no app details for {d}")), 10000);
            \\  const h = SteamClient.Apps.RegisterForAppDetails({d}, (d) => {{
            \\    clearTimeout(t); h.unregister();
            \\    resolve({{ launch: d.strLaunchOptions ?? "", tool: d.strCompatToolName ?? "", forced: d.bCompatToolForced ?? null }});
            \\  }});
            \\}})
        , .{ app_id, app_id }));
        const object = switch (value) {
            .object => |o| o,
            else => return error.Protocol,
        };
        return .{
            .launch_options = stringField(object, "launch") orelse return error.Protocol,
            .compat_tool = stringField(object, "tool") orelse return error.Protocol,
            .compat_tool_forced = switch (object.get("forced") orelse .null) {
                .bool => |b| b,
                else => null,
            },
        };
    }

    /// Run `expression` in the page, wait for a promise it returns, and give back the value.
    fn evaluate(s: *Session, expression: []const u8) !std.json.Value {
        const request = try s.arena.print(
            \\{{"id":{d},"method":"Runtime.evaluate","params":{{"expression":{f},"awaitPromise":true,"returnByValue":true}}}}
        , .{ request_id, std.json.fmt(expression, .{}) });
        var mask: [4]u8 = undefined;
        s.io.random(&mask);
        var frame: std.ArrayList(u8) = .empty;
        try encodeFrame(s.arena, &frame, .text, request, mask);
        try s.writer.interface.writeAll(frame.items);
        try s.writer.interface.flush();

        while (true) {
            const message = try readMessage(s.arena, &s.reader.interface);
            const reply = std.json.parseFromSliceLeaky(std.json.Value, s.arena, message, .{}) catch continue;
            switch (evaluateResult(reply) orelse continue) {
                .value => |v| return v,
                .failed => |text| {
                    s.last_error = text;
                    return error.Evaluate;
                },
            }
        }
    }
};

/// Connect to Steam's DevTools port. Null when the port is closed or the UI has not loaded
/// its `SharedJSContext` page yet.
pub fn open(arena: std.mem.Allocator, io: Io, port: u16) !?Session {
    const targets = httpGet(arena, io, port, "/json") catch return null;
    const url = try sharedContextUrl(arena, targets) orelse return null;
    const path = websocketPath(url, port) orelse return error.Protocol;

    var session: Session = undefined;
    session.arena = arena;
    session.io = io;
    session.last_error = "";
    session.stream = try connect(io, port);
    errdefer session.stream.close(io);
    session.reader = session.stream.reader(io, try arena.alloc(u8, 64 * 1024));
    session.writer = session.stream.writer(io, try arena.alloc(u8, 16 * 1024));

    var key_bytes: [16]u8 = undefined;
    io.random(&key_bytes);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &key_bytes);
    try session.writer.interface.print(
        "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
        .{ path, host, port, key },
    );
    try session.writer.interface.flush();

    const status = try session.reader.interface.takeDelimiterInclusive('\n');
    if (std.mem.find(u8, status, " 101 ") == null) return error.Handshake;
    while (true) {
        const line = try session.reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r\n"), "")) break;
    }
    return session;
}

fn connect(io: Io, port: u16) !Io.net.Stream {
    const address = try Io.net.IpAddress.parse(host, port);
    return address.connect(io, .{ .mode = .stream });
}

/// A plain HTTP/1.1 GET on the local DevTools port. The port answers with a `Content-Length`
/// and keeps the connection open, so the body is exactly that many bytes after the headers.
fn httpGet(arena: std.mem.Allocator, io: Io, port: u16, path: []const u8) ![]const u8 {
    const stream = try connect(io, port);
    defer stream.close(io);
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n", .{ path, host, port });
    try writer.interface.flush();

    var read_buf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    return readHttpResponse(arena, &reader.interface);
}

/// The body of an HTTP response with status 200 and a `Content-Length`.
fn readHttpResponse(arena: std.mem.Allocator, reader: *Io.Reader) ![]const u8 {
    const status = try reader.takeDelimiterInclusive('\n');
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 200")) return error.Protocol;
    var length: ?usize = null;
    while (true) {
        const line = std.mem.trimEnd(u8, try reader.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "Content-Length")) {
            length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch return error.Protocol;
        }
    }
    const n = length orelse return error.Protocol;
    if (n > max_response_bytes) return error.Protocol;
    const body = try arena.alloc(u8, n);
    try reader.readSliceAll(body);
    return body;
}

/// The WebSocket URL of the `SharedJSContext` target in a DevTools `/json` listing.
fn sharedContextUrl(arena: std.mem.Allocator, listing: []const u8) !?[]const u8 {
    const Target = struct { title: []const u8 = "", webSocketDebuggerUrl: []const u8 = "" };
    const targets = std.json.parseFromSliceLeaky([]const Target, arena, listing, .{ .ignore_unknown_fields = true }) catch
        return error.Protocol;
    for (targets) |t| {
        if (std.mem.eql(u8, t.title, "SharedJSContext") and t.webSocketDebuggerUrl.len != 0) return t.webSocketDebuggerUrl;
    }
    return null;
}

/// The path of a `ws://127.0.0.1:<port>/...` URL, or null for any other host or port.
fn websocketPath(url: []const u8, port: u16) ?[]const u8 {
    var prefix_buf: [64]u8 = undefined;
    const prefix = std.mem.print(&prefix_buf, "ws://{s}:{d}/", .{ host, port }) catch return null;
    if (!std.mem.startsWith(u8, url, prefix)) return null;
    return url[prefix.len - 1 ..];
}

const EvaluateResult = union(enum) { value: std.json.Value, failed: []const u8 };

/// The outcome of the reply to request `request_id`: `result.result.value`, or the message of
/// a protocol error or JavaScript exception. Null for any other message.
fn evaluateResult(reply: std.json.Value) ?EvaluateResult {
    const object = objectOf(reply) orelse return null;
    const id = object.get("id") orelse return null;
    if (id != .integer or id.integer != request_id) return null;
    if (objectOf(object.get("error") orelse .null)) |err| {
        return .{ .failed = stringField(err, "message") orelse "protocol error" };
    }
    const result = objectOf(object.get("result") orelse .null) orelse return .{ .failed = "no result" };
    if (objectOf(result.get("exceptionDetails") orelse .null)) |details| {
        const exception = objectOf(details.get("exception") orelse .null);
        const description = if (exception) |e| stringField(e, "description") else null;
        return .{ .failed = description orelse stringField(details, "text") orelse "exception" };
    }
    const inner = objectOf(result.get("result") orelse .null) orelse return .{ .value = .null };
    return .{ .value = inner.get("value") orelse .null };
}

fn objectOf(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |o| o,
        else => null,
    };
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

// ─── WebSocket frames (RFC 6455) ────────────────────────────────────────────

const Opcode = enum(u4) { continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

/// Append one final frame. A client must mask every frame it sends.
fn encodeFrame(gpa: std.mem.Allocator, out: *std.ArrayList(u8), opcode: Opcode, payload: []const u8, mask: [4]u8) !void {
    try out.append(gpa, 0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len < 126) {
        try out.append(gpa, 0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try out.append(gpa, 0x80 | 126);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(payload.len))));
    } else {
        try out.append(gpa, 0x80 | 127);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u64, payload.len)));
    }
    try out.appendSlice(gpa, &mask);
    for (payload, 0..) |byte, i| try out.append(gpa, byte ^ mask[i % 4]);
}

const Frame = struct { fin: bool, opcode: Opcode, payload: []const u8 };

/// Read one frame. A server's frames are not masked, but a masked one is decoded too.
fn readFrame(gpa: std.mem.Allocator, reader: *Io.Reader) !Frame {
    const b0 = try reader.takeByte();
    const b1 = try reader.takeByte();
    var len: u64 = b1 & 0x7f;
    if (len == 126) {
        len = std.mem.readInt(u16, (try reader.takeArray(2)), .big);
    } else if (len == 127) {
        len = std.mem.readInt(u64, (try reader.takeArray(8)), .big);
    }
    if (len > max_response_bytes) return error.Protocol;
    var mask: ?[4]u8 = null;
    if (b1 & 0x80 != 0) mask = (try reader.takeArray(4)).*;
    const payload = try gpa.alloc(u8, @intCast(len));
    try reader.readSliceAll(payload);
    if (mask) |m| {
        for (payload, 0..) |*byte, i| byte.* ^= m[i % 4];
    }
    return .{ .fin = b0 & 0x80 != 0, .opcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0)))), .payload = payload };
}

/// Read one whole text or binary message, joining its continuation frames. Pings and pongs
/// are skipped; DevTools does not send them to a client that does not ask.
fn readMessage(gpa: std.mem.Allocator, reader: *Io.Reader) ![]const u8 {
    var message: std.ArrayList(u8) = .empty;
    while (true) {
        const frame = try readFrame(gpa, reader);
        switch (frame.opcode) {
            .close => return error.Closed,
            .ping, .pong => continue,
            else => {},
        }
        try message.appendSlice(gpa, frame.payload);
        if (frame.fin) return message.items;
    }
}

// ─── tests ──────────────────────────────────────────────────────────────────

test {
    // `open` and `Session` run only against a live Steam client; analyze them here anyway.
    _ = &open;
    _ = &Session.setLaunchOptions;
    _ = &Session.setCompatTool;
    _ = &Session.details;
}

test "encodeFrame masks the payload and picks the length form" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mask = [4]u8{ 1, 2, 3, 4 };

    var short: std.ArrayList(u8) = .empty;
    try encodeFrame(a, &short, .text, "Hi", mask);
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x82, 1, 2, 3, 4, 'H' ^ 1, 'i' ^ 2 }, short.items);

    var medium: std.ArrayList(u8) = .empty;
    try encodeFrame(a, &medium, .text, &@as([300]u8, @splat('x')), mask);
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x80 | 126, 0x01, 0x2c }, medium.items[0..4]);
    try std.testing.expectEqual(@as(usize, 4 + 4 + 300), medium.items.len);

    var long: std.ArrayList(u8) = .empty;
    try encodeFrame(a, &long, .binary, &@as([70000]u8, @splat(0)), mask);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 0x80 | 127, 0, 0, 0, 0, 0, 1, 0x11, 0x70 }, long.items[0..10]);
}

test "readFrame decodes its own encoding, masked or not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var bytes: std.ArrayList(u8) = .empty;
    try encodeFrame(a, &bytes, .text, &@as([200]u8, @splat('z')), .{ 9, 8, 7, 6 });
    var reader: Io.Reader = .fixed(bytes.items);
    const frame = try readFrame(a, &reader);
    try std.testing.expect(frame.fin);
    try std.testing.expectEqual(Opcode.text, frame.opcode);
    try std.testing.expectEqualSlices(u8, &@as([200]u8, @splat('z')), frame.payload);

    var server: Io.Reader = .fixed(&.{ 0x81, 0x03, 'a', 'b', 'c' });
    try std.testing.expectEqualStrings("abc", (try readFrame(a, &server)).payload);
}

test "readMessage joins continuation frames and skips pings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var reader: Io.Reader = .fixed(&.{
        0x01, 0x02, '{', '"', // text, not final
        0x89, 0x00, // ping
        0x80, 0x02, 'a', '"', // continuation, final
        0x81, 0x01, '}', // the next message
    });
    try std.testing.expectEqualStrings("{\"a\"", try readMessage(arena.allocator(), &reader));
    try std.testing.expectEqualStrings("}", try readMessage(arena.allocator(), &reader));
    var closing: Io.Reader = .fixed(&.{ 0x88, 0x00 });
    try std.testing.expectError(error.Closed, readMessage(arena.allocator(), &closing));
}

test "readHttpResponse reads exactly Content-Length bytes, with or without a space" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tight: Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Type:application/json\r\nContent-Length:4\r\n\r\n[{}]trailing");
    try std.testing.expectEqualStrings("[{}]", try readHttpResponse(arena.allocator(), &tight));
    var spaced: Io.Reader = .fixed("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n[]");
    try std.testing.expectEqualStrings("[]", try readHttpResponse(arena.allocator(), &spaced));
    var missing: Io.Reader = .fixed("HTTP/1.1 404 Not Found\r\n\r\n");
    try std.testing.expectError(error.Protocol, readHttpResponse(arena.allocator(), &missing));
}

test "sharedContextUrl finds the SteamClient page and websocketPath takes its path" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const listing =
        \\[ { "title": "Steam", "type": "page", "webSocketDebuggerUrl": "ws://127.0.0.1:8080/devtools/page/AAA" },
        \\  { "title": "SharedJSContext", "type": "page", "webSocketDebuggerUrl": "ws://127.0.0.1:8080/devtools/page/BBB" } ]
    ;
    const url = (try sharedContextUrl(arena.allocator(), listing)).?;
    try std.testing.expectEqualStrings("/devtools/page/BBB", websocketPath(url, 8080).?);
    try std.testing.expectEqual(@as(?[]const u8, null), websocketPath(url, 9222));
    try std.testing.expectEqual(@as(?[]const u8, null), try sharedContextUrl(arena.allocator(), "[]"));
}

test "evaluateResult takes the value of our reply and ignores other messages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: std.mem.Allocator, s: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, s, .{});
        }
    }.f;
    const ours = evaluateResult(try parse(a, "{\"id\":1,\"result\":{\"result\":{\"type\":\"object\",\"value\":{\"launch\":\"x\"}}}}")).?;
    try std.testing.expectEqualStrings("x", ours.value.object.get("launch").?.string);
    try std.testing.expect(evaluateResult(try parse(a, "{\"method\":\"Runtime.consoleAPICalled\"}")) == null);
    try std.testing.expect(evaluateResult(try parse(a, "{\"id\":2,\"result\":{}}")) == null);

    const thrown = evaluateResult(try parse(a,
        \\{"id":1,"result":{"result":{"type":"object"},"exceptionDetails":{"text":"Uncaught","exception":{"description":"TypeError: x is not a function"}}}}
    )).?;
    try std.testing.expectEqualStrings("TypeError: x is not a function", thrown.failed);
    const protocol = evaluateResult(try parse(a, "{\"id\":1,\"error\":{\"code\":-32000,\"message\":\"no context\"}}")).?;
    try std.testing.expectEqualStrings("no context", protocol.failed);
}
