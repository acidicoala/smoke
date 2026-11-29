//! Reading the export and import names of a PE image off disk, for PE32 and PE32+. Fields
//! are read at explicit offsets because a file buffer carries no alignment guarantee.

const std = @import("std");

pub const Error = error{ NotPe, Truncated, Unsupported, OutOfMemory };

/// A function that the image imports by name. Imports by ordinal carry no name and are
/// left out.
pub const Import = struct {
    dll: []const u8,
    name: []const u8,
};

const dir_export = 0;
const dir_import = 1;
const dir_delay_import = 13;

/// The names in the image's export directory, borrowed from `bytes`.
pub fn exports(gpa: std.mem.Allocator, bytes: []const u8) Error![][]const u8 {
    const image = try Image.parse(bytes);
    const dir = image.directory(dir_export) orelse return gpa.alloc([]const u8, 0) catch error.OutOfMemory;
    const base = try image.offset(dir.rva);

    const count = try read(u32, bytes, base + 24);
    const names_off = try image.offset(try read(u32, bytes, base + 32));

    const out = gpa.alloc([]const u8, count) catch return error.OutOfMemory;
    errdefer gpa.free(out);
    for (out, 0..) |*name, i| {
        name.* = try image.cstr(try read(u32, bytes, names_off + 4 * i));
    }
    return out;
}

/// The functions that the image imports by name, borrowed from `bytes`.
pub fn imports(gpa: std.mem.Allocator, bytes: []const u8) Error![]Import {
    const image = try Image.parse(bytes);
    var out: std.ArrayList(Import) = .empty;
    errdefer out.deinit(gpa);
    const dir = image.directory(dir_import) orelse return out.toOwnedSlice(gpa) catch error.OutOfMemory;

    // One 20-byte descriptor per DLL, ended by an all-zero one.
    var desc = try image.offset(dir.rva);
    while (true) : (desc += 20) {
        const lookup = try read(u32, bytes, desc);
        const name_rva = try read(u32, bytes, desc + 12);
        const address = try read(u32, bytes, desc + 16);
        if (lookup == 0 and name_rva == 0 and address == 0) break;

        const dll = try image.cstr(name_rva);
        // The lookup table, or the address table when a linker left the lookup table out.
        var thunk = try image.offset(if (lookup != 0) lookup else address);
        thunks: while (true) {
            const entry: u64 = if (image.is_64) try read(u64, bytes, thunk) else try read(u32, bytes, thunk);
            thunk += if (image.is_64) 8 else 4;
            if (entry == 0) break;
            const by_ordinal = entry >> (if (image.is_64) 63 else 31) != 0;
            if (by_ordinal) continue :thunks;
            // A hint/name entry: a 2-byte hint, then the name.
            const hint_name: u32 = @truncate(entry);
            const name = try image.cstr(std.math.add(u32, hint_name, 2) catch return error.Truncated);
            out.append(gpa, .{ .dll = dll, .name = name }) catch return error.OutOfMemory;
        }
    }
    return out.toOwnedSlice(gpa) catch error.OutOfMemory;
}

/// The DLLs in the image's delay-import directory, borrowed from `bytes`. The loader maps
/// such a DLL on the first call into it, through the normal search order. A packer such as
/// SteamStub hides the real import table but leaves this directory readable.
pub fn delayImportDlls(gpa: std.mem.Allocator, bytes: []const u8) Error![][]const u8 {
    const image = try Image.parse(bytes);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    const dir = image.directory(dir_delay_import) orelse return out.toOwnedSlice(gpa) catch error.OutOfMemory;

    // One 32-byte descriptor per DLL, ended by one with no name.
    var desc = try image.offset(dir.rva);
    while (true) : (desc += 32) {
        const attributes = try read(u32, bytes, desc);
        const name = try read(u32, bytes, desc + 4);
        if (name == 0) break;
        // Bit 0 clear marks an old descriptor that holds virtual addresses, not RVAs.
        const name_rva: u32 = if (attributes & 1 != 0) name else std.math.cast(
            u32,
            std.math.sub(u64, name, image.image_base) catch return error.Truncated,
        ) orelse return error.Truncated;
        out.append(gpa, try image.cstr(name_rva)) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(gpa) catch error.OutOfMemory;
}

const Directory = struct { rva: u32, size: u32 };

/// The parts of the headers that RVA lookups need.
const Image = struct {
    bytes: []const u8,
    is_64: bool,
    image_base: u64,
    /// File offset of the data directory table, and its entry count.
    dirs: usize,
    dir_count: u32,
    /// File offset of the section table, and its entry count.
    sections: usize,
    section_count: u16,

    fn parse(bytes: []const u8) Error!Image {
        if (bytes.len < 0x40) return error.Truncated;
        if (!std.mem.startsWith(u8, bytes, "MZ")) return error.NotPe;
        const pe = try read(u32, bytes, 0x3c);
        if (!std.mem.eql(u8, try slice(bytes, pe, 4), "PE\x00\x00")) return error.NotPe;

        const coff = @as(usize, pe) + 4;
        const section_count = try read(u16, bytes, coff + 2);
        const optional_size = try read(u16, bytes, coff + 16);
        const optional = coff + 20;

        const is_64 = switch (try read(u16, bytes, optional)) {
            0x10b => false,
            0x20b => true,
            else => return error.Unsupported,
        };
        // PE32+ widens ImageBase and the four stack and heap sizes, which moves the
        // data directories 16 bytes further.
        return .{
            .bytes = bytes,
            .is_64 = is_64,
            .image_base = if (is_64) try read(u64, bytes, optional + 24) else try read(u32, bytes, optional + 28),
            .dir_count = try read(u32, bytes, optional + @as(usize, if (is_64) 108 else 92)),
            .dirs = optional + @as(usize, if (is_64) 112 else 96),
            .sections = optional + optional_size,
            .section_count = section_count,
        };
    }

    fn directory(self: Image, index: u32) ?Directory {
        if (index >= self.dir_count) return null;
        const at = self.dirs + 8 * @as(usize, index);
        const rva = read(u32, self.bytes, at) catch return null;
        const size = read(u32, self.bytes, at + 4) catch return null;
        if (rva == 0 or size == 0) return null;
        return .{ .rva = rva, .size = size };
    }

    /// The file offset that holds `rva`, found through the section that maps it.
    fn offset(self: Image, rva: u32) Error!usize {
        var i: usize = 0;
        while (i < self.section_count) : (i += 1) {
            const sec = self.sections + 40 * i;
            const virtual_size = try read(u32, self.bytes, sec + 8);
            const virtual_address = try read(u32, self.bytes, sec + 12);
            const raw_size = try read(u32, self.bytes, sec + 16);
            const raw_pointer = try read(u32, self.bytes, sec + 20);
            const span = @max(virtual_size, raw_size);
            if (rva >= virtual_address and rva - virtual_address < span) {
                return @as(usize, raw_pointer) + (rva - virtual_address);
            }
        }
        return error.Truncated;
    }

    fn cstr(self: Image, rva: u32) Error![]const u8 {
        const start = try self.offset(rva);
        if (start >= self.bytes.len) return error.Truncated;
        const len = std.mem.findScalar(u8, self.bytes[start..], 0) orelse return error.Truncated;
        return self.bytes[start..][0..len];
    }
};

fn slice(bytes: []const u8, off: usize, len: usize) Error![]const u8 {
    const end = std.math.add(usize, off, len) catch return error.Truncated;
    if (end > bytes.len) return error.Truncated;
    return bytes[off..end];
}

fn read(T: type, bytes: []const u8, off: usize) Error!T {
    return std.mem.readInt(T, (try slice(bytes, off, @sizeOf(T)))[0..@sizeOf(T)], .little);
}

// ─── tests ──────────────────────────────────────────────────────────────────

/// A minimal image: headers, then one section at RVA 0x1000 (file offset 0x200) holding an
/// export directory for `SteamAPI_Init` and `SteamAPI_Shutdown`, an import directory for
/// `steam_api64.dll` with `SteamAPI_RunCallbacks`, one ordinal import, and `GetDLCCount`, and a
/// delay-import directory for `DINPUT8.dll` and `WINMM.dll`. A PE32 image names `WINMM.dll` by
/// an old 32-bit virtual address, which a PE32+ image cannot hold, so there it is an RVA too.
fn synthetic(gpa: std.mem.Allocator, is_64: bool) ![]u8 {
    const buf = try gpa.alloc(u8, 0x600);
    @memset(buf, 0);
    const put = struct {
        fn int(b: []u8, T: type, off: usize, v: T) void {
            std.mem.writeInt(T, b[off..][0..@sizeOf(T)], v, .little);
        }
        fn str(b: []u8, off: usize, s: []const u8) void {
            @memcpy(b[off..][0..s.len], s);
        }
    };
    const section_rva = 0x1000;
    const section_raw = 0x200;
    const at = struct {
        // File offset of an RVA inside the one section.
        fn file(rva: u32) usize {
            return rva - section_rva + section_raw;
        }
    };

    put.str(buf, 0, "MZ");
    put.int(buf, u32, 0x3c, 0x80);
    put.str(buf, 0x80, "PE\x00\x00");
    const coff = 0x84;
    const optional_size: u16 = if (is_64) 0xf0 else 0xe0;
    put.int(buf, u16, coff + 2, 1); // one section
    put.int(buf, u16, coff + 16, optional_size);
    const optional = coff + 20;
    put.int(buf, u16, optional, if (is_64) 0x20b else 0x10b);
    put.int(buf, u32, optional + @as(usize, if (is_64) 108 else 92), 16);
    const dirs = optional + @as(usize, if (is_64) 112 else 96);
    put.int(buf, u32, dirs, 0x1000); // export directory
    put.int(buf, u32, dirs + 4, 40);
    put.int(buf, u32, dirs + 8, 0x1100); // import directory
    put.int(buf, u32, dirs + 12, 40);
    put.int(buf, u32, dirs + 13 * 8, 0x1200); // delay-import directory
    put.int(buf, u32, dirs + 13 * 8 + 4, 96);
    const image_base: u64 = if (is_64) 0x140000000 else 0x400000;
    if (is_64) put.int(buf, u64, optional + 24, image_base) else put.int(buf, u32, optional + 28, @intCast(image_base));

    const sec = optional + optional_size;
    put.str(buf, sec, ".rdata");
    put.int(buf, u32, sec + 8, 0x400); // virtual size
    put.int(buf, u32, sec + 12, section_rva);
    put.int(buf, u32, sec + 16, 0x400); // raw size
    put.int(buf, u32, sec + 20, section_raw);

    // Export directory: two names, through a name pointer table at 0x1040.
    put.int(buf, u32, at.file(0x1000) + 24, 2);
    put.int(buf, u32, at.file(0x1000) + 32, 0x1040);
    put.int(buf, u32, at.file(0x1040), 0x1060);
    put.int(buf, u32, at.file(0x1044), 0x1070);
    put.str(buf, at.file(0x1060), "SteamAPI_Init");
    put.str(buf, at.file(0x1070), "SteamAPI_Shutdown");

    // Import directory: one descriptor, then the all-zero terminator.
    put.int(buf, u32, at.file(0x1100), 0x1140); // lookup table
    put.int(buf, u32, at.file(0x1100) + 12, 0x1180); // DLL name
    put.int(buf, u32, at.file(0x1100) + 16, 0x1160); // address table
    put.str(buf, at.file(0x1180), "steam_api64.dll");
    const entry_size: usize = if (is_64) 8 else 4;
    const lookup = at.file(0x1140);
    if (is_64) {
        put.int(buf, u64, lookup, 0x11a0);
        put.int(buf, u64, lookup + entry_size, (1 << 63) | 5); // by ordinal
        put.int(buf, u64, lookup + 2 * entry_size, 0x11c0);
    } else {
        put.int(buf, u32, lookup, 0x11a0);
        put.int(buf, u32, lookup + entry_size, (1 << 31) | 5);
        put.int(buf, u32, lookup + 2 * entry_size, 0x11c0);
    }
    put.str(buf, at.file(0x11a0) + 2, "SteamAPI_RunCallbacks");
    put.str(buf, at.file(0x11c0) + 2, "GetDLCCount");

    // Delay-import directory: two descriptors, then a nameless one.
    put.int(buf, u32, at.file(0x1200), 1);
    put.int(buf, u32, at.file(0x1200) + 4, 0x1280);
    if (is_64) {
        put.int(buf, u32, at.file(0x1220), 1);
        put.int(buf, u32, at.file(0x1220) + 4, 0x1290);
    } else {
        put.int(buf, u32, at.file(0x1220), 0);
        put.int(buf, u32, at.file(0x1220) + 4, @intCast(image_base + 0x1290));
    }
    put.str(buf, at.file(0x1280), "DINPUT8.dll");
    put.str(buf, at.file(0x1290), "WINMM.dll");
    return buf;
}

test "exports and imports read both PE32 and PE32+" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |is_64| {
        const bytes = try synthetic(gpa, is_64);
        defer gpa.free(bytes);

        const names = try exports(gpa, bytes);
        defer gpa.free(names);
        try std.testing.expectEqual(@as(usize, 2), names.len);
        try std.testing.expectEqualStrings("SteamAPI_Init", names[0]);
        try std.testing.expectEqualStrings("SteamAPI_Shutdown", names[1]);

        const imported = try imports(gpa, bytes);
        defer gpa.free(imported);
        // The ordinal import has no name and is left out.
        try std.testing.expectEqual(@as(usize, 2), imported.len);
        try std.testing.expectEqualStrings("steam_api64.dll", imported[0].dll);
        try std.testing.expectEqualStrings("SteamAPI_RunCallbacks", imported[0].name);
        try std.testing.expectEqualStrings("GetDLCCount", imported[1].name);
    }
}

test "delay imports read both RVA and old virtual-address descriptors" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |is_64| {
        const bytes = try synthetic(gpa, is_64);
        defer gpa.free(bytes);

        const dlls = try delayImportDlls(gpa, bytes);
        defer gpa.free(dlls);
        try std.testing.expectEqual(@as(usize, 2), dlls.len);
        try std.testing.expectEqualStrings("DINPUT8.dll", dlls[0]);
        try std.testing.expectEqualStrings("WINMM.dll", dlls[1]);
    }
}

test "a delay-import name below the image base is rejected, not misread" {
    const gpa = std.testing.allocator;
    const bytes = try synthetic(gpa, false);
    defer gpa.free(bytes);
    // The old descriptor's address now lies below the image base.
    std.mem.writeInt(u32, bytes[0x200 + 0x220 + 4 ..][0..4], 0x1290, .little);
    try std.testing.expectError(error.Truncated, delayImportDlls(gpa, bytes));
}

test "an image without the directories has no exports and no imports" {
    const gpa = std.testing.allocator;
    const bytes = try synthetic(gpa, true);
    defer gpa.free(bytes);
    // Clear the directory count, as a stripped image can have.
    std.mem.writeInt(u32, bytes[0x84 + 20 + 108 ..][0..4], 0, .little);

    const names = try exports(gpa, bytes);
    defer gpa.free(names);
    try std.testing.expectEqual(@as(usize, 0), names.len);
    const imported = try imports(gpa, bytes);
    defer gpa.free(imported);
    try std.testing.expectEqual(@as(usize, 0), imported.len);
    const delayed = try delayImportDlls(gpa, bytes);
    defer gpa.free(delayed);
    try std.testing.expectEqual(@as(usize, 0), delayed.len);
}

test "a non-PE or truncated buffer is rejected, not misread" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.Truncated, exports(gpa, "MZ"));
    try std.testing.expectError(error.NotPe, exports(gpa, "\x7fELF" ++ @as([0x40]u8, @splat(0))));

    const bytes = try synthetic(gpa, false);
    defer gpa.free(bytes);
    try std.testing.expectError(error.Truncated, imports(gpa, bytes[0..0x220]));
    bytes[0x84 + 20] = 0x07; // unknown optional header magic
    try std.testing.expectError(error.Unsupported, exports(gpa, bytes));
}
