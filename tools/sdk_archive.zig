//! Extracts the files that a tool needs from a Steamworks SDK archive.

const std = @import("std");
const Io = std.Io;

pub const File = struct { path: []const u8, bytes: []const u8 };

/// Every entry of the archive at `zip_path` whose path satisfies `wanted`, in archive order.
/// The entries pass through a scratch folder under `work_path`, which is removed afterwards.
pub fn extract(
    arena: std.mem.Allocator,
    io: Io,
    zip_path: []const u8,
    work_path: []const u8,
    wanted: *const fn ([]const u8) bool,
    max_bytes: usize,
) ![]File {
    const cwd = Io.Dir.cwd();
    const scratch = try std.Io.Dir.path.join(arena, &.{ work_path, std.Io.Dir.path.stem(zip_path) });
    cwd.deleteTree(io, scratch) catch {};
    try cwd.createDirPath(io, scratch);
    defer cwd.deleteTree(io, scratch) catch {};
    var dest = try cwd.openDir(io, scratch, .{});
    defer dest.close(io);

    const archive = try readableArchive(arena, io, zip_path, scratch);
    const file = try cwd.openFile(io, archive, .{});
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var it = try std.zip.Iterator.init(&reader);

    var out: std.ArrayList(File) = .empty;
    var filename_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (try it.next()) |entry| {
        if (entry.filename_len > filename_buf.len) continue;
        const filename = filename_buf[0..entry.filename_len];
        try reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
        try reader.interface.readSliceAll(filename);
        if (!wanted(filename)) continue;

        const path = try arena.dupe(u8, filename);
        try entry.extract(&reader, .{}, &filename_buf, dest);
        const bytes = try dest.readFileAlloc(io, path, arena, .limited(max_bytes));
        try out.append(arena, .{ .path = path, .bytes = bytes });
    }
    return out.toOwnedSlice(arena);
}

/// The path of a copy of the archive that `std.zip` can read. `std.zip` finds the end record
/// only at the very end of the file, but some SDK archives carry bytes after it. Such an
/// archive is copied into `scratch` without them; any other is used as it is.
fn readableArchive(arena: std.mem.Allocator, io: Io, zip_path: []const u8, scratch: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, zip_path, arena, .limited(1 << 30));
    const end = archiveEnd(bytes) orelse return zip_path;
    if (end == bytes.len) return zip_path;

    const trimmed = try std.Io.Dir.path.join(arena, &.{ scratch, "trimmed.zip" });
    try cwd.writeFile(io, .{ .sub_path = trimmed, .data = bytes[0..end] });
    return trimmed;
}

/// The offset just past the archive's end record and its comment, or null if it has none.
fn archiveEnd(bytes: []const u8) ?usize {
    const at = std.mem.findLast(u8, bytes, &std.zip.end_record_sig) orelse return null;
    if (at + @sizeOf(std.zip.EndRecord) > bytes.len) return null;
    const comment_len = std.mem.readInt(u16, bytes[at + 20 ..][0..2], .little);
    const end = at + @sizeOf(std.zip.EndRecord) + comment_len;
    return if (end <= bytes.len) end else null;
}

test "archiveEnd finds the end of the end record, past any comment, before trailing bytes" {
    var bytes = @as([8]u8, @splat(0xAA)) ++ std.zip.end_record_sig ++ @as([18]u8, @splat(0)) ++ "hi".* ++ [_]u8{ 0, 0, 0 };
    std.mem.writeInt(u16, bytes[8 + 20 ..][0..2], 2, .little); // a two-byte comment
    try std.testing.expectEqual(@as(?usize, 8 + 22 + 2), archiveEnd(&bytes));
    try std.testing.expectEqual(@as(?usize, null), archiveEnd("no end record here"));
}
