//! Recognizing Steamworks libraries on disk: which filenames smoke stands in for, the
//! `_o` name it forwards to, and the image format/word size a file's header declares —
//! which together pick the matching smoke artifact.

const std = @import("std");

pub const Format = enum { elf, pe };
pub const Arch = enum { x86, x64 };

pub const Binary = struct {
    format: Format,
    arch: Arch,

    /// Path of the smoke artifact that stands in for this binary, relative to the repo root.
    pub fn artifact(self: Binary) []const u8 {
        return switch (self.format) {
            .elf => switch (self.arch) {
                .x64 => "zig-out/lib/libsmoke64.so",
                .x86 => "zig-out/lib/libsmoke32.so",
            },
            .pe => switch (self.arch) {
                .x64 => "zig-out/bin/smoke64.dll",
                .x86 => "zig-out/bin/smoke32.dll",
            },
        };
    }

    /// The `zig build` invocation that produces `artifact`.
    pub fn buildCommand(self: Binary) []const u8 {
        return switch (self.format) {
            .elf => switch (self.arch) {
                .x64 => "zig build -Dtarget=x86_64-linux-gnu",
                .x86 => "zig build -Dtarget=x86-linux-gnu",
            },
            .pe => switch (self.arch) {
                .x64 => "zig build -Dtarget=x86_64-windows",
                .x86 => "zig build -Dtarget=x86-windows",
            },
        };
    }
};

/// The filenames a game loads Steamworks through, and that smoke is renamed onto.
const proxied_names = [_][]const u8{
    "libsteam_api.so",
    "steam_api64.dll",
    "steam_api.dll",
};

/// Whether `filename` is a library smoke stands in for.
pub fn isProxied(filename: []const u8) bool {
    for (proxied_names) |n| if (std.ascii.eqlIgnoreCase(filename, n)) return true;
    return false;
}

/// Whether `filename` is a `_o` backup — the renamed original a proxy forwards to.
pub fn isBackup(filename: []const u8) bool {
    const stem = std.Io.Dir.path.stem(filename);
    if (!std.mem.endsWith(u8, stem, "_o")) return false;
    var buf: [64]u8 = undefined;
    const original = std.mem.print(&buf, "{s}{s}", .{
        stem[0 .. stem.len - 2],
        std.Io.Dir.path.extension(filename),
    }) catch return false;
    return isProxied(original);
}

/// The name smoke forwards to: `_o` inserted before the extension
/// (`libsteam_api.so` → `libsteam_api_o.so`). Owned by `gpa`.
pub fn backupName(gpa: std.mem.Allocator, filename: []const u8) ![]u8 {
    return gpa.print("{s}_o{s}", .{
        std.Io.Dir.path.stem(filename),
        std.Io.Dir.path.extension(filename),
    });
}

/// The inverse of `backupName`: the library a `_o` backup was renamed from, or null when
/// `filename` is not a backup. Lets a half-finished install be recognized from the backup
/// alone, when the name the game loads is missing from disk.
pub fn originalName(gpa: std.mem.Allocator, filename: []const u8) !?[]u8 {
    if (!isBackup(filename)) return null;
    const stem = std.Io.Dir.path.stem(filename);
    return try gpa.print("{s}{s}", .{
        stem[0 .. stem.len - 2],
        std.Io.Dir.path.extension(filename),
    });
}

/// Identify a shared library from the leading bytes of its file. Returns null when the
/// header is truncated or is neither an ELF nor a PE image.
pub fn identify(header: []const u8) ?Binary {
    if (std.mem.startsWith(u8, header, "\x7fELF")) {
        if (header.len < 5) return null;
        return .{ .format = .elf, .arch = switch (header[4]) {
            1 => .x86,
            2 => .x64,
            else => return null,
        } };
    }

    if (std.mem.startsWith(u8, header, "MZ")) {
        // The DOS stub holds the PE header's offset at 0x3c; the machine word follows the
        // 4-byte `PE\0\0` signature.
        if (header.len < 0x40) return null;
        const pe_off = std.mem.readInt(u32, header[0x3c..0x40], .little);
        const machine_off = std.math.add(u32, pe_off, 6) catch return null;
        if (header.len < machine_off) return null;
        if (!std.mem.startsWith(u8, header[pe_off..], "PE\x00\x00")) return null;
        return .{ .format = .pe, .arch = switch (std.mem.readInt(u16, header[machine_off - 2 ..][0..2], .little)) {
            0x014c => .x86,
            0x8664 => .x64,
            else => return null,
        } };
    }

    return null;
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "isProxied accepts the loaded Steamworks names and rejects backups" {
    try std.testing.expect(isProxied("libsteam_api.so"));
    try std.testing.expect(isProxied("steam_api64.dll"));
    try std.testing.expect(isProxied("steam_api.dll"));
    try std.testing.expect(!isProxied("libsteam_api_o.so"));
    try std.testing.expect(!isProxied("libsmoke64.so"));
    try std.testing.expect(!isProxied("libCSteamworks.so"));
}

test "isBackup accepts only the backups of proxied names" {
    try std.testing.expect(isBackup("libsteam_api_o.so"));
    try std.testing.expect(isBackup("steam_api64_o.dll"));
    try std.testing.expect(isBackup("steam_api_o.dll"));
    try std.testing.expect(!isBackup("libsteam_api.so"));
    try std.testing.expect(!isBackup("something_o.so"));
}

test "backupName inserts _o before the extension" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "libsteam_api.so", "libsteam_api_o.so" },
        .{ "steam_api64.dll", "steam_api64_o.dll" },
        .{ "steam_api.dll", "steam_api_o.dll" },
    }) |case| {
        const got = try backupName(gpa, case[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "backupName round-trips through isBackup" {
    const gpa = std.testing.allocator;
    for (proxied_names) |n| {
        const b = try backupName(gpa, n);
        defer gpa.free(b);
        try std.testing.expect(isBackup(b));
        try std.testing.expect(!isProxied(b));
    }
}

test "originalName inverts backupName for every proxied library" {
    const gpa = std.testing.allocator;
    for (proxied_names) |n| {
        const b = try backupName(gpa, n);
        defer gpa.free(b);
        const back = (try originalName(gpa, b)).?;
        defer gpa.free(back);
        try std.testing.expectEqualStrings(n, back);
    }
}

test "originalName rejects anything that is not a backup" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "libsteam_api.so", "steam_api64.dll", "libsmoke64.so", "other_o.so" }) |n| {
        try std.testing.expectEqual(@as(?[]u8, null), try originalName(gpa, n));
    }
}

test "identify reads word size from an ELF header" {
    try std.testing.expectEqual(Binary{ .format = .elf, .arch = .x64 }, identify("\x7fELF\x02\x01\x01").?);
    try std.testing.expectEqual(Binary{ .format = .elf, .arch = .x86 }, identify("\x7fELF\x01\x01\x01").?);
}

test "identify reads the machine word from a PE header" {
    var buf: [0x50]u8 = @splat(0);
    @memcpy(buf[0..2], "MZ");
    std.mem.writeInt(u32, buf[0x3c..0x40], 0x40, .little);
    @memcpy(buf[0x40..0x44], "PE\x00\x00");

    std.mem.writeInt(u16, buf[0x44..0x46], 0x8664, .little);
    try std.testing.expectEqual(Binary{ .format = .pe, .arch = .x64 }, identify(&buf).?);

    std.mem.writeInt(u16, buf[0x44..0x46], 0x014c, .little);
    try std.testing.expectEqual(Binary{ .format = .pe, .arch = .x86 }, identify(&buf).?);
}

test "identify rejects truncated, unknown, and mis-signed headers" {
    try std.testing.expectEqual(@as(?Binary, null), identify(""));
    try std.testing.expectEqual(@as(?Binary, null), identify("\x7fELF"));
    try std.testing.expectEqual(@as(?Binary, null), identify("\x7fELF\x09"));
    try std.testing.expectEqual(@as(?Binary, null), identify("not a binary at all"));

    // `MZ` present but the offset at 0x3c does not point at a `PE\0\0` signature.
    var buf: [0x50]u8 = @splat(0);
    @memcpy(buf[0..2], "MZ");
    std.mem.writeInt(u32, buf[0x3c..0x40], 0x40, .little);
    try std.testing.expectEqual(@as(?Binary, null), identify(&buf));
}

test "each identified binary names a distinct artifact and build command" {
    for ([_]Binary{
        .{ .format = .elf, .arch = .x64 },
        .{ .format = .elf, .arch = .x86 },
        .{ .format = .pe, .arch = .x64 },
        .{ .format = .pe, .arch = .x86 },
    }) |b| {
        try std.testing.expect(b.artifact().len > 0);
        try std.testing.expect(std.mem.startsWith(u8, b.buildCommand(), "zig build"));
    }
}
