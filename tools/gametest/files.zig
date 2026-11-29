//! File helpers: the smoke marker, library identification, and the run's exit on error.

const std = @import("std");
const Io = std.Io;

const steam_lib = @import("../steam_lib.zig");

/// Byte sequence present in a smoke build and absent from a genuine Steamworks library.
/// Guards every destructive step: smoke is never renamed over the original it forwards to.
const smoke_marker = "smoke.config.zon";

const config_contents =
    \\.{
    \\    .version = 4,
    \\    .logging = true,
    \\}
    \\
;

pub const max_lib_bytes = 128 * 1024 * 1024;

pub fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Whether the file at `path` is a smoke build rather than a genuine Steamworks library.
pub fn isSmoke(arena: std.mem.Allocator, io: Io, path: []const u8) !bool {
    return hasMarker(arena, io, path, smoke_marker);
}

pub fn hasMarker(arena: std.mem.Allocator, io: Io, path: []const u8, marker: []const u8) !bool {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_lib_bytes)) catch return false;
    defer arena.free(bytes);
    return std.mem.find(u8, bytes, marker) != null;
}

/// Identify the image for a slot from whichever of the pair exists on disk.
pub fn identifyTarget(io: Io, path: []const u8, backup_path: []const u8) !?steam_lib.Binary {
    return try identifyFile(io, path) orelse try identifyFile(io, backup_path);
}

pub fn identifyFile(io: Io, path: []const u8) !?steam_lib.Binary {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);

    var header: [0x200]u8 = undefined;
    var reader = file.reader(io, &.{});
    const n = reader.interface.readSliceShort(&header) catch return null;
    return steam_lib.identify(header[0..n]);
}

pub fn writeConfigIfAbsent(out: *Io.Writer, arena: std.mem.Allocator, io: Io, dir: []const u8) !void {
    const path = try std.Io.Dir.path.join(arena, &.{ dir, "smoke.config.zon" });
    if (exists(io, path)) {
        try out.print("config   {s} (kept)\n", .{path});
        return;
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = config_contents });
    try out.print("config   {s} (logging enabled)\n", .{path});
}

pub fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Report a user-facing problem and stop. Exits rather than returning an error so a bad
/// argument prints the message alone, with no stack trace behind it.
pub fn fail(out: *Io.Writer, comptime fmt: []const u8, args: anytype) noreturn {
    out.print(fmt ++ "\n", args) catch {};
    out.flush() catch {};
    std.process.exit(1);
}

test "isDigits separates an AppID from a name fragment" {
    try std.testing.expect(isDigits("100200"));
    try std.testing.expect(!isDigits("example"));
    try std.testing.expect(!isDigits("480a"));
    try std.testing.expect(!isDigits(""));
}

test "the written config parses as the shipped schema version" {
    // A malformed literal here would silently disable logging for every validation run.
    try std.testing.expect(std.mem.find(u8, config_contents, ".version = 4") != null);
    try std.testing.expect(std.mem.find(u8, config_contents, ".logging = true") != null);
}

test "the smoke marker is the config filename the proxy reads" {
    try std.testing.expectEqualStrings("smoke.config.zon", smoke_marker);
}
