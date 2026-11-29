//! Compile-time platform facts (the `kb::platform` equivalent), derived from `builtin`,
//! plus the proxied-module names smoke speaks in.

const builtin = @import("builtin");

pub const is_windows = builtin.target.os.tag == .windows;
pub const is_linux = builtin.target.os.tag == .linux;
pub const is_64 = @sizeOf(usize) == 8;

/// Process bitness: 32 or 64, from the pointer width.
pub const bitness: u8 = if (is_64) 64 else 32;

/// The proxied library's module name (filename stem, no extension): the name smoke
/// masquerades as on disk. Windows distinguishes bitness in the name (`steam_api64`
/// vs `steam_api`); Linux uses `libsteam_api` for both.
pub const steam_api_module = if (is_windows)
    (if (is_64) "steam_api64" else "steam_api")
else
    "libsteam_api";

/// The steamclient module name (where `CreateInterface` lives). 64-bit Windows Steam names it
/// `steamclient64`; Linux uses `steamclient` for both.
pub const steamclient_module = if (is_windows and is_64) "steamclient64" else "steamclient";

/// Proton's bridge to the Linux Steam client. It patches the native steamclient so that every
/// call lands in its own exports, which overwrites a detour installed before the patch.
pub const proton_steamclient_module = "lsteamclient";

/// The read-only data section holding interface version strings: PE `.rdata` / ELF `.rodata`.
pub const read_only_section = if (is_windows) ".rdata" else ".rodata";

/// Compare two module names the way the loader does: case-insensitively on Windows,
/// case-sensitively elsewhere.
pub fn moduleNameEql(a: []const u8, b: []const u8) bool {
    const std = @import("std");
    return if (is_windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// The original (renamed) library's filename, loaded in proxy mode: the proxied module
/// with an `_o` suffix and the platform's shared-object extension. Install renames the
/// real library to this and our proxy takes its place.
pub const original_library_name = steam_api_module ++ "_o" ++ (if (is_windows) ".dll" else ".so");

test "bitness and original library name agree with the build target" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u8, if (is_64) 64 else 32), bitness);
    try std.testing.expect(std.mem.startsWith(u8, original_library_name, steam_api_module));
    try std.testing.expect(std.mem.endsWith(u8, original_library_name, if (is_windows) "_o.dll" else "_o.so"));
}
