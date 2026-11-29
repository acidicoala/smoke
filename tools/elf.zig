//! Reading an ELF file's dynamic symbol table off disk, for either word size — the host
//! tool inspects 32- and 64-bit images alike, so the native-width aliases in `std.elf`
//! do not apply. Fields are read at explicit offsets because a file buffer carries no
//! alignment guarantee.

const std = @import("std");

pub const Error = error{ NotElf, Truncated, Unsupported, OutOfMemory };

pub const Symbol = struct {
    name: []const u8,
    /// False for `SHN_UNDEF` — a symbol the image imports rather than provides.
    defined: bool,
    /// `STT_FUNC`. Data symbols are reported too, so callers can filter.
    func: bool,
};

const sht_dynsym = 11;
const stt_func = 2;
const shn_undef = 0;

/// Every entry of the image's `.dynsym`, with names borrowed from `bytes`.
pub fn dynamicSymbols(gpa: std.mem.Allocator, bytes: []const u8) Error![]Symbol {
    if (bytes.len < 64) return error.Truncated;
    if (!std.mem.startsWith(u8, bytes, "\x7fELF")) return error.NotElf;

    const is_64 = switch (bytes[4]) {
        1 => false,
        2 => true,
        else => return error.Unsupported,
    };
    // Both production targets are little-endian; a big-endian image is not something the
    // proxy could stand in for anyway.
    if (bytes[5] != 1) return error.Unsupported;

    const sh_off = if (is_64) try read(u64, bytes, 0x28) else try read(u32, bytes, 0x20);
    const sh_entsize = if (is_64) try read(u16, bytes, 0x3a) else try read(u16, bytes, 0x2e);
    const sh_num = if (is_64) try read(u16, bytes, 0x3c) else try read(u16, bytes, 0x30);
    if (sh_entsize == 0) return error.Unsupported;

    // Locate `.dynsym` by type; its `sh_link` names the string table holding its names.
    var i: u16 = 0;
    while (i < sh_num) : (i += 1) {
        const sh = std.math.add(u64, sh_off, @as(u64, i) * sh_entsize) catch return error.Truncated;
        const base = std.math.cast(usize, sh) orelse return error.Truncated;
        if (try read(u32, bytes, base + 4) != sht_dynsym) continue;

        const sym_off = if (is_64) try read(u64, bytes, base + 0x18) else try read(u32, bytes, base + 0x10);
        const sym_size = if (is_64) try read(u64, bytes, base + 0x20) else try read(u32, bytes, base + 0x14);
        const link = if (is_64) try read(u32, bytes, base + 0x28) else try read(u32, bytes, base + 0x18);

        const str = try sectionSlice(bytes, sh_off, sh_entsize, sh_num, link, is_64);
        const syms = try slice(bytes, sym_off, sym_size);
        return parseSymbols(gpa, syms, str, is_64);
    }

    // No `.dynsym` at all: a static image imports nothing and exports nothing dynamically.
    return gpa.alloc(Symbol, 0) catch error.OutOfMemory;
}

fn parseSymbols(
    gpa: std.mem.Allocator,
    syms: []const u8,
    str: []const u8,
    is_64: bool,
) Error![]Symbol {
    const entry: usize = if (is_64) 24 else 16;
    var out: std.ArrayList(Symbol) = .empty;
    errdefer out.deinit(gpa);

    var off: usize = 0;
    while (off + entry <= syms.len) : (off += entry) {
        const name_off = try read(u32, syms, off);
        // The two word sizes order the symbol struct differently.
        const info = if (is_64) syms[off + 4] else syms[off + 12];
        const shndx = if (is_64) try read(u16, syms, off + 6) else try read(u16, syms, off + 14);

        const name = cstr(str, name_off) orelse continue;
        if (name.len == 0) continue;
        out.append(gpa, .{
            .name = name,
            .defined = shndx != shn_undef,
            .func = (info & 0xf) == stt_func,
        }) catch return error.OutOfMemory;
    }

    return out.toOwnedSlice(gpa) catch error.OutOfMemory;
}

/// The bytes of section `index`.
fn sectionSlice(
    bytes: []const u8,
    sh_off: u64,
    sh_entsize: u16,
    sh_num: u16,
    index: u32,
    is_64: bool,
) Error![]const u8 {
    if (index >= sh_num) return error.Truncated;
    const sh = std.math.add(u64, sh_off, @as(u64, index) * sh_entsize) catch return error.Truncated;
    const base = std.math.cast(usize, sh) orelse return error.Truncated;
    const off = if (is_64) try read(u64, bytes, base + 0x18) else try read(u32, bytes, base + 0x10);
    const size = if (is_64) try read(u64, bytes, base + 0x20) else try read(u32, bytes, base + 0x14);
    return slice(bytes, off, size);
}

fn slice(bytes: []const u8, off: u64, size: u64) Error![]const u8 {
    const start = std.math.cast(usize, off) orelse return error.Truncated;
    const len = std.math.cast(usize, size) orelse return error.Truncated;
    const end = std.math.add(usize, start, len) catch return error.Truncated;
    if (end > bytes.len) return error.Truncated;
    return bytes[start..end];
}

fn read(T: type, bytes: []const u8, off: usize) Error!T {
    const n = @sizeOf(T);
    if (off + n > bytes.len) return error.Truncated;
    return std.mem.readInt(T, bytes[off..][0..n], .little);
}

/// The NUL-terminated string at `off` in a string table.
fn cstr(str: []const u8, off: u32) ?[]const u8 {
    if (off >= str.len) return null;
    const rest = str[off..];
    const end = std.mem.findScalar(u8, rest, 0) orelse rest.len;
    return rest[0..end];
}

// ─── tests ──────────────────────────────────────────────────────────────────

/// Build a minimal ELF holding one undefined function and one defined function, so the
/// parser is exercised without depending on a build artifact.
fn synthetic(gpa: std.mem.Allocator, is_64: bool) ![]u8 {
    const sh_entsize: usize = if (is_64) 64 else 40;
    const sym_entsize: usize = if (is_64) 24 else 16;
    const sh_off: usize = 128;
    const sym_off: usize = sh_off + 3 * sh_entsize;
    const str_off: usize = sym_off + 3 * sym_entsize;
    const strtab = "\x00SteamAPI_Init\x00SteamAPI_Shutdown\x00";
    const total = str_off + strtab.len;

    const b = try gpa.alloc(u8, total);
    @memset(b, 0);
    @memcpy(b[0..4], "\x7fELF");
    b[4] = if (is_64) 2 else 1;
    b[5] = 1;

    if (is_64) {
        std.mem.writeInt(u64, b[0x28..][0..8], sh_off, .little);
        std.mem.writeInt(u16, b[0x3a..][0..2], @intCast(sh_entsize), .little);
        std.mem.writeInt(u16, b[0x3c..][0..2], 3, .little);
    } else {
        std.mem.writeInt(u32, b[0x20..][0..4], @intCast(sh_off), .little);
        std.mem.writeInt(u16, b[0x2e..][0..2], @intCast(sh_entsize), .little);
        std.mem.writeInt(u16, b[0x30..][0..2], 3, .little);
    }

    // Section 1: .dynsym (type 11, link -> section 2). Section 2: its string table.
    const s1 = sh_off + sh_entsize;
    const s2 = sh_off + 2 * sh_entsize;
    std.mem.writeInt(u32, b[s1 + 4 ..][0..4], sht_dynsym, .little);
    if (is_64) {
        std.mem.writeInt(u64, b[s1 + 0x18 ..][0..8], sym_off, .little);
        std.mem.writeInt(u64, b[s1 + 0x20 ..][0..8], 3 * sym_entsize, .little);
        std.mem.writeInt(u32, b[s1 + 0x28 ..][0..4], 2, .little);
        std.mem.writeInt(u64, b[s2 + 0x18 ..][0..8], str_off, .little);
        std.mem.writeInt(u64, b[s2 + 0x20 ..][0..8], strtab.len, .little);
    } else {
        std.mem.writeInt(u32, b[s1 + 0x10 ..][0..4], @intCast(sym_off), .little);
        std.mem.writeInt(u32, b[s1 + 0x14 ..][0..4], @intCast(3 * sym_entsize), .little);
        std.mem.writeInt(u32, b[s1 + 0x18 ..][0..4], 2, .little);
        std.mem.writeInt(u32, b[s2 + 0x10 ..][0..4], @intCast(str_off), .little);
        std.mem.writeInt(u32, b[s2 + 0x14 ..][0..4], @intCast(strtab.len), .little);
    }

    // Symbol 1: undefined SteamAPI_Init. Symbol 2: defined SteamAPI_Shutdown.
    const y1 = sym_off + sym_entsize;
    const y2 = sym_off + 2 * sym_entsize;
    std.mem.writeInt(u32, b[y1..][0..4], 1, .little);
    std.mem.writeInt(u32, b[y2..][0..4], 15, .little);
    if (is_64) {
        b[y1 + 4] = stt_func;
        std.mem.writeInt(u16, b[y1 + 6 ..][0..2], shn_undef, .little);
        b[y2 + 4] = stt_func;
        std.mem.writeInt(u16, b[y2 + 6 ..][0..2], 1, .little);
    } else {
        b[y1 + 12] = stt_func;
        std.mem.writeInt(u16, b[y1 + 14 ..][0..2], shn_undef, .little);
        b[y2 + 12] = stt_func;
        std.mem.writeInt(u16, b[y2 + 14 ..][0..2], 1, .little);
    }

    @memcpy(b[str_off..][0..strtab.len], strtab);
    return b;
}

test "dynamicSymbols separates imports from exports, for both word sizes" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |is_64| {
        const image = try synthetic(gpa, is_64);
        defer gpa.free(image);

        const syms = try dynamicSymbols(gpa, image);
        defer gpa.free(syms);

        try std.testing.expectEqual(@as(usize, 2), syms.len);
        try std.testing.expectEqualStrings("SteamAPI_Init", syms[0].name);
        try std.testing.expect(!syms[0].defined);
        try std.testing.expect(syms[0].func);
        try std.testing.expectEqualStrings("SteamAPI_Shutdown", syms[1].name);
        try std.testing.expect(syms[1].defined);
    }
}

test "a non-ELF or truncated buffer is rejected, not misread" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.Truncated, dynamicSymbols(gpa, "short"));
    try std.testing.expectError(error.NotElf, dynamicSymbols(gpa, &@as([128]u8, @splat(0))));

    // Valid magic, nonsense class.
    var bad: [128]u8 = @splat(0);
    @memcpy(bad[0..4], "\x7fELF");
    bad[4] = 9;
    try std.testing.expectError(error.Unsupported, dynamicSymbols(gpa, &bad));
}

test "an image with no .dynsym yields no symbols" {
    const gpa = std.testing.allocator;
    var b: [128]u8 = @splat(0);
    @memcpy(b[0..4], "\x7fELF");
    b[4] = 2;
    b[5] = 1;
    std.mem.writeInt(u16, b[0x3c..][0..2], 0, .little); // zero sections
    std.mem.writeInt(u16, b[0x3a..][0..2], 64, .little);

    const syms = try dynamicSymbols(gpa, &b);
    defer gpa.free(syms);
    try std.testing.expectEqual(@as(usize, 0), syms.len);
}
