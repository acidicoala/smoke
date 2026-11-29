//! smoke — a Steamworks DLC-unlocker proxy library built on `pouch`.
//!
//! This file is the module root. It wires the OS loader entry points to
//! `smoke.init` / `smoke.shutdown` and re-exports the submodules so their unit
//! tests are reachable in the test build's import graph.

const builtin = @import("builtin");
const std = @import("std");
const pouch = @import("pouch");
const logger = pouch.logger;

// Route pouch's internal `std.log` diagnostics through its console/file sinks. The
// console sink is off by default, so this stays silent until a consumer enables it.
//
// `signal_stack_size = null` drops std's per-thread alternate signal stack, a 256 KiB
// `threadlocal` buffer. When the proxy is preloaded (hook mode), its thread-local
// storage joins the static TLS block that glibc carves out of every thread's stack, so
// a game thread created with a small stack fails in `pthread_create`. smoke spawns no
// threads of its own and needs no alternate signal stack.
pub const std_options: std.Options = .{
    .logFn = logger.logFn,
    .signal_stack_size = null,
};

// ── Submodule surface ────────────────────────────────────────────────────────
pub const smoke = @import("smoke.zig");
pub const original = @import("original.zig");
pub const platform = @import("platform.zig");
pub const proxy_exports = @import("proxy_exports.zig");
pub const update = @import("update.zig");
pub const steam = struct {
    pub const abi = @import("steam/abi.zig");
    pub const interfaces = @import("steam/interfaces.zig");
    pub const client = @import("steam/client.zig");
    pub const virtuals = @import("steam/virtuals.zig");
};

// ── Windows entry ────────────────────────────────────────────────────────────
// pouch links libc, so the MinGW CRT owns the DLL entry point and calls the symbol
// `DllMain`. Zig's start code exports that symbol only for a `DllMain` that is not
// `winapi`, so smoke exports its own; without the export the CRT calls a stub and smoke
// never initializes.
comptime {
    if (builtin.target.os.tag == .windows and !builtin.is_test) {
        @export(&@import("entry_windows.zig").DllMain, .{ .name = "DllMain", .visibility = .hidden });
    }
}

// ── Linux entry ──────────────────────────────────────────────────────────────
// A shared object has no DllMain, so register an `.init_array` constructor instead.
// Skipped under the test runner so `zig build test` does not run init on startup.
comptime {
    if (builtin.target.os.tag == .linux and !builtin.is_test) {
        _ = @import("entry_linux.zig");
    }
}

test {
    _ = smoke;
    _ = original;
    _ = platform;
    _ = proxy_exports;
    _ = update;
    _ = steam.abi;
    _ = steam.interfaces;
    _ = steam.client;
    _ = steam.virtuals;
}
