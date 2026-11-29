//! On-disk JSON cache of fetched DLC data (the `kb::cache` equivalent, which pouch
//! dropped as no-pouch-consumer-needs-it). Implemented directly on `std.Io.Dir` + std.json.
//!
//! Entries live as `<cacheDir>/<key>.json`. A read miss (no file, unreadable, or
//! malformed) is reported as `error.NotFound` so callers fall back to a fresh fetch.

const std = @import("std");
const pouch = @import("pouch");
const win = pouch.win;

const paths = @import("paths.zig");

pub const Error = error{ NotFound, WriteFailed, OutOfMemory };

const max_file_bytes = 8 * 1024 * 1024;

/// Read `<cacheDir>/<key>.json` and parse it into `T`. The returned `Parsed(T)` owns its
/// allocations; the caller deinits it. Any failure to read or parse is a miss.
pub fn get(T: type, gpa: std.mem.Allocator, key: []const u8) Error!std.json.Parsed(T) {
    const path = try filePath(gpa, key);
    defer gpa.free(path);

    // A hook calls this on a game thread, whose stack can be too small for std's Windows
    // file operations.
    const Read = struct {
        path: []const u8,
        gpa: std.mem.Allocator,
        bytes: ?[]u8 = null,
        fn run(read: *@This()) void {
            const io = std.Options.debug_io;
            read.bytes = std.Io.Dir.cwd().readFileAlloc(io, read.path, read.gpa, .limited(max_file_bytes)) catch null;
        }
    };
    var read: Read = .{ .path = path, .gpa = gpa };
    win.onLargeStack(&read, Read.run);
    const bytes = read.bytes orelse return error.NotFound;
    defer gpa.free(bytes);

    // `alloc_always` so the returned `Parsed` arena owns every string — `bytes` is freed here.
    return std.json.parseFromSlice(T, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.NotFound;
}

/// Serialize `value` to JSON and store it under `<cacheDir>/<key>.json`, creating the
/// cache directory if needed. Writes to a temp sibling then renames, so a reader never
/// observes a half-written file.
pub fn put(gpa: std.mem.Allocator, key: []const u8, value: anytype) Error!void {
    const dir_path = paths.cacheDir(gpa) catch return error.WriteFailed;
    defer gpa.free(dir_path);

    const json = std.json.Stringify.valueAlloc(gpa, value, .{}) catch return error.OutOfMemory;
    defer gpa.free(json);

    const final_path = try filePath(gpa, key);
    defer gpa.free(final_path);
    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return error.OutOfMemory;
    defer gpa.free(tmp_path);

    // A large stack for the file operations, as in `get`.
    const Write = struct {
        dir_path: []const u8,
        tmp_path: []const u8,
        final_path: []const u8,
        json: []const u8,
        written: bool = false,
        fn run(write: *@This()) void {
            const io = std.Options.debug_io;
            const cwd = std.Io.Dir.cwd();
            cwd.createDirPath(io, write.dir_path) catch return;
            cwd.writeFile(io, .{ .sub_path = write.tmp_path, .data = write.json }) catch return;
            cwd.rename(write.tmp_path, cwd, write.final_path, io) catch return;
            write.written = true;
        }
    };
    var write: Write = .{ .dir_path = dir_path, .tmp_path = tmp_path, .final_path = final_path, .json = json };
    win.onLargeStack(&write, Write.run);
    if (!write.written) return error.WriteFailed;
}

/// `<cacheDir>/<key>.json`, owned by `gpa`.
fn filePath(gpa: std.mem.Allocator, key: []const u8) Error![]u8 {
    const dir = paths.cacheDir(gpa) catch return error.NotFound;
    defer gpa.free(dir);
    const name = gpa.print("{s}.json", .{key}) catch return error.OutOfMemory;
    defer gpa.free(name);
    return std.Io.Dir.path.join(gpa, &.{ dir, name }) catch error.OutOfMemory;
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "put then get round-trips a typed value through the on-disk cache" {
    const Payload = struct { app: u32, names: []const []const u8 };
    const value = Payload{ .app = 480, .names = &.{ "a", "b" } };

    try put(std.testing.allocator, "smoke_test_roundtrip", value);

    const parsed = try get(Payload, std.testing.allocator, "smoke_test_roundtrip");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 480), parsed.value.app);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.names.len);
    try std.testing.expectEqualStrings("b", parsed.value.names[1]);

    // Clean up the artifact so reruns start fresh.
    const io = std.Options.debug_io;
    const path = try filePath(std.testing.allocator, "smoke_test_roundtrip");
    defer std.testing.allocator.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "get reports a miss for an absent key" {
    try std.testing.expectError(
        error.NotFound,
        get(struct { x: u32 }, std.testing.allocator, "smoke_test_definitely_absent_key"),
    );
}
