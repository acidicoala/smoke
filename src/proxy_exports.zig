//! Linux export forwarding. On Windows the proxy forwards via a linker `.def`
//! (see build.zig); Linux has no such mechanism, so when smoke stands in as
//! `libsteam_api.so` it must itself export every steam_api symbol the game links
//! against and tail-call the genuine library for each.
//!
//! For every name in `res/steam_api_exports.txt` we emit a `naked` stub that jumps
//! through a per-export pointer slot. `init` fills the slots from the original library
//! (resolved via the caller's `resolve` — a dlsym against `libsteam_api_o.so`). A naked
//! jump preserves every register and the stack, so one stub forwards any signature/ABI.
//!
//! Generation is gated to Linux: on Windows this module exports nothing and `init` is a
//! no-op.

const builtin = @import("builtin");
const std = @import("std");

const enabled = builtin.target.os.tag == .linux;

/// The forwarded export names (one per line in the embedded list), as NUL-terminated
/// comptime slices so they can be both `@export`ed and looked up by C string. Built in two
/// passes (count, then fill) to stay O(n) at comptime over the ~1k-entry list.
pub const names: []const [:0]const u8 = blk: {
    @setEvalBranchQuota(2_000_000);
    const raw = @embedFile("steam_api_exports");

    var count: usize = 0;
    var counter = std.mem.tokenizeScalar(u8, raw, '\n');
    while (counter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len != 0 and !isDataExport(trimmed)) count += 1;
    }

    var arr: [count][:0]const u8 = undefined;
    var i: usize = 0;
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or isDataExport(trimmed)) continue;
        arr[i] = trimmed ++ ""; // append the comptime NUL sentinel
        i += 1;
    }
    const final = arr;
    break :blk &final;
};

/// Exports that are variables in the genuine library, not functions. A `jmp` stub cannot stand
/// in for a variable: a reader would get the stub's instruction bytes as the value, and a
/// preloaded proxy would also take the name over from the genuine library's own references
/// to it. So no stub is emitted, and the name stays with the genuine library.
const data_exports = [_][]const u8{"g_pSteamClientGameServer"};

fn isDataExport(name: []const u8) bool {
    for (data_exports) |d| {
        if (std.mem.eql(u8, name, d)) return true;
    }
    return false;
}

/// Runtime-resolved target addresses, one per export, indexed in lockstep with `names`. Each
/// starts at its diagnostic stub, so a call that has no target logs the name and aborts,
/// instead of jumping to address 0.
var slots: [names.len]?*anyopaque = missing_stubs;

/// One stub per export, for a slot that the original library does not fill.
const missing_stubs: [names.len]?*anyopaque = blk: {
    @setEvalBranchQuota(2_000_000);
    var arr: [names.len]?*anyopaque = undefined;
    for (&arr, 0..) |*slot, i| slot.* = @ptrCast(@constCast(&Missing(i).call));
    break :blk arr;
};

fn Missing(comptime i: usize) type {
    return struct {
        // The caller's arguments are never read, so one signature serves every export.
        fn call() callconv(.c) noreturn {
            missingExport(names[i]);
        }
    };
}

fn missingExport(name: []const u8) noreturn {
    pouch_logger.err("{s} was called, but the original library is not loaded or does not export it", .{
        .src = @src(),
        .args = .{name},
    });
    std.process.abort();
}

/// Proxy mode: fill the forwarding slots from the just-loaded original at `path` (the
/// renamed `*_o` library). A `NOLOAD` dlopen returns its handle without a fresh load.
/// No-op off Linux.
pub fn initFromLibraryPath(gpa: std.mem.Allocator, path: []const u8) void {
    if (!enabled) return;
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(path_z);
    fillFrom(dlopen(path_z.ptr, RTLD_NOW | RTLD_NOLOAD));
}

/// Hook mode: fill the forwarding slots from an already-mapped module named `name_z`
/// (e.g. `"libsteam_api.so"`). No-op off Linux.
pub fn initFromLoadedModule(name_z: [*:0]const u8) void {
    if (!enabled) return;
    fillFrom(dlopen(name_z, RTLD_NOW | RTLD_NOLOAD));
}

/// Hook mode, original not yet mapped (Linux LD_PRELOAD: the loader bound the game's
/// steam_api imports to us instead). Load the genuine library found on disk at `path_z` — a
/// real `dlopen`, not `NOLOAD` — fill the forwarding slots from it, and return its handle so
/// the caller can record the base. Null off Linux or if the load fails.
pub fn loadOriginal(path_z: [*:0]const u8) ?*anyopaque {
    if (!enabled) return null;
    const handle = dlopen(path_z, RTLD_NOW) orelse return null;
    fillFrom(handle);
    return handle;
}

/// Resolve every export against `original_handle` (a dlopen handle) into the slots.
fn fillFrom(original_handle: ?*anyopaque) void {
    const h = original_handle orelse return;
    var resolved: usize = 0;
    for (names, 0..) |name, i| {
        if (dlsym(h, name.ptr)) |target| {
            slots[i] = target;
            resolved += 1;
        } else {
            slots[i] = missing_stubs[i];
        }
    }
    pouch_logger.info("proxy exports: resolved {d}/{d}", .{ .src = @src(), .args = .{ resolved, names.len } });
}

// Linux export-forwarding FFI, centralized here (the only consumer). dlopen with NOLOAD
// returns a handle to an already-mapped library without a fresh load.
extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
const RTLD_NOW: c_int = 2;
const RTLD_NOLOAD: c_int = 4;

const pouch_logger = @import("pouch").logger;

/// The symbol the stubs reach `slots` through. A `naked` function has no stack frame, so
/// the slot address must be one the assembler resolves itself. An `"m"` input operand does
/// not qualify: the compiler is free to materialize it through a stack temporary, and it
/// does — spilling into the caller's stack and then jumping to that spill slot instead of
/// to the target. The name keeps the reference inside the assembly, where nothing can
/// insert a frame.
const slots_symbol = "smoke_proxy_slots";

/// One forwarder per export, generated at comptime. `Stub(i).func` jumps to `slots[i]`
/// without disturbing any argument register or the stack, so a single stub forwards any
/// signature and ABI.
fn Stub(comptime i: usize) type {
    return struct {
        fn func() callconv(.naked) void {
            const offset = i * @sizeOf(?*anyopaque);
            if (builtin.target.cpu.arch == .x86_64) {
                // A single indirect jump through a RIP-relative slot: no scratch register,
                // so there is nothing to clobber and no register state to preserve.
                asm volatile (std.fmt.comptimePrint(
                        "jmp *{s}+{d}(%%rip)",
                        .{ slots_symbol, offset },
                    ));
            } else {
                // i386 has no PC-relative data addressing, so the slot address is derived
                // from the instruction pointer. `call`/`pop` is stack-neutral and touches
                // only memory below %esp, where cdecl keeps nothing — arguments sit above
                // it. %eax is caller-saved and never carries a cdecl argument.
                asm volatile (std.fmt.comptimePrint(
                        \\ call 1f
                        \\1:
                        \\ pop %%eax
                        \\ movl {s}+{d}-1b(%%eax), %%eax
                        \\ jmp *%%eax
                    , .{ slots_symbol, offset }) ::: .{ .eax = true });
            }
        }
    };
}

// The naked stubs are emitted only for the real library artifact, never the test binary:
// the test runner exercises `names` parsing, not forwarding, and the self-hosted x86_64
// backend the test build uses cannot encode naked asm (the library build forces LLVM).
comptime {
    if (enabled and !builtin.is_test) {
        @setEvalBranchQuota(2_000_000);
        // The stubs name this symbol in their assembly, so it needs a fixed symbol name. Zig
        // 0.17 removed internal linkage, whose suggested replacement is not to export at all;
        // that leaves no name the assembly can use. Hidden visibility keeps the symbol local
        // to the library and out of the steam_api surface the proxy exports.
        @export(&slots, .{ .name = slots_symbol, .visibility = .hidden });
        for (names, 0..) |name, i| {
            @export(&Stub(i).func, .{ .name = name, .linkage = .strong });
        }
    }
}

test "the forwarded export list parses to NUL-terminated names" {
    try std.testing.expect(names.len > 1000); // the steam_api surface is ~1k symbols
    for (names) |name| {
        try std.testing.expect(name.len > 0);
        try std.testing.expectEqual(@as(u8, 0), name.ptr[name.len]); // sentinel present
    }
    // A couple of well-known flat exports must be present.
    var found_run = false;
    var found_shutdown = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "SteamAPI_RunCallbacks")) found_run = true;
        if (std.mem.eql(u8, name, "SteamAPI_Shutdown")) found_shutdown = true;
    }
    try std.testing.expect(found_run and found_shutdown);
}

test "slots start at their stubs, and an original that lacks a name keeps the stub" {
    if (!enabled) return error.SkipZigTest;
    for (slots, missing_stubs) |slot, stub| try std.testing.expectEqual(stub, slot);
    try std.testing.expect(missing_stubs[0] != missing_stubs[1]); // one stub per name

    // libc exports none of the Steam API names, so every slot must keep its stub.
    const libc = dlopen("libc.so.6", RTLD_NOW) orelse return error.SkipZigTest;
    fillFrom(libc);
    for (slots, missing_stubs) |slot, stub| try std.testing.expectEqual(stub, slot);
}

test "variables in the export list get no forwarding stub" {
    for (data_exports) |d| {
        // Each listed variable must be in the raw list, or this filter has gone stale.
        try std.testing.expect(std.mem.find(u8, @embedFile("steam_api_exports"), d) != null);
        for (names) |name| try std.testing.expect(!std.mem.eql(u8, name, d));
    }
}
