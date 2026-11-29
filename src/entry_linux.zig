//! Linux loader entry: `.init_array` / `.fini_array` slots the dynamic loader calls when the
//! shared object is mapped and unmapped — the ELF equivalent of DllMain's PROCESS_ATTACH /
//! PROCESS_DETACH (proxy mode, or LD_PRELOADed hook mode).

const smoke = @import("smoke.zig");

fn onLoad() callconv(.c) void {
    // The loader gives us no module handle on Linux. Any code address inside this object
    // identifies it to pouch's loader queries (moduleFileName/getSections resolve a module
    // from an address it covers), so pass our own function pointer as the self handle.
    smoke.init(@ptrCast(@constCast(&onLoad)));
}

fn onUnload() callconv(.c) void {
    smoke.shutdown();
}

// One pointer-sized slot each in `.init_array` / `.fini_array`; the dynamic loader calls
// them at load and unload time respectively.
// They are exported only so the linker keeps them; hidden visibility keeps them out of the
// dynamic symbol table, which should carry the steam_api surface and nothing else.
const smoke_init_array_entry: *const fn () callconv(.c) void linksection(".init_array") = &onLoad;
const smoke_fini_array_entry: *const fn () callconv(.c) void linksection(".fini_array") = &onUnload;

comptime {
    @export(&smoke_init_array_entry, .{ .name = "smoke_init_array_entry", .visibility = .hidden });
    @export(&smoke_fini_array_entry, .{ .name = "smoke_fini_array_entry", .visibility = .hidden });
}
