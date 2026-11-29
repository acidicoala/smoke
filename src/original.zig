//! Loading and tracking the original (proxied) Steamworks library, plus proxy-vs-hook
//! mode detection.
//!
//! In **proxy mode** smoke is renamed to `steam_api*` on disk, so the loader maps it in
//! place of the original; we load the renamed original (`steam_api*_o`) from our own
//! directory and the linker-emitted forwarders pass every flat call through to it.
//! In **hook mode** smoke was injected (LD_PRELOAD / late injection) and the genuine
//! library is already mapped; we just locate its base.

const std = @import("std");
const builtin = @import("builtin");
const pouch = @import("pouch");
const lib = pouch.lib;
const lib_events = pouch.lib_events;
const logger = pouch.logger;

const paths = @import("smoke").paths;
const platform = @import("platform.zig");
const proxy_exports = @import("proxy_exports.zig");

pub const Error = error{ LoadFailed, SelfPathUnavailable, OutOfMemory };

var dyn_lib: ?lib.DynLib = null;
var base_handle: ?*anyopaque = null;
var hook_mode = false;

/// True when smoke was injected rather than standing in for the library on disk.
pub fn isHookMode() bool {
    return hook_mode;
}

/// The base address of the original library's mapped image (the currency
/// `lib.getSections` consumes), or null before it is resolved.
pub fn baseHandle() ?*anyopaque {
    return base_handle;
}

/// Decide proxy vs hook mode by comparing the self filename stem to the proxied module
/// name: equal ⇒ we are the on-disk `steam_api*` (proxy); otherwise we were injected.
/// Defaults to hook mode if the self path can't be resolved (the safer assumption — it
/// avoids trying to load a sibling `_o` library that proxy mode alone expects).
pub fn detectHookMode() bool {
    const path = paths.selfPath() catch {
        hook_mode = true;
        return true;
    };
    const stem = lib_events.pathStem(path);
    hook_mode = !platform.moduleNameEql(stem, platform.steam_api_module);
    return hook_mode;
}

/// Proxy mode: load the renamed original (`<selfDir>/steam_api*_o.<ext>`) and record its
/// base. The forwarders resolve against this image at first call.
pub fn loadProxy(gpa: std.mem.Allocator) Error!void {
    const dir = paths.selfDir(gpa) catch return error.SelfPathUnavailable;
    defer gpa.free(dir);
    const full = std.Io.Dir.path.join(gpa, &.{ dir, platform.original_library_name }) catch
        return error.OutOfMemory;
    defer gpa.free(full);

    dyn_lib = lib.DynLib.open(full) catch return error.LoadFailed;
    base_handle = resolveBase();

    // Linux has no linker-level forwarding; fill the runtime forwarder slots from the
    // now-loaded original. No-op off Linux.
    proxy_exports.initFromLibraryPath(gpa, full);
}

/// Hook mode: reach the genuine library so the forwarder stubs can tail-call it.
///
/// When it is already mapped (Windows hook mode, or Linux where it loaded under its own
/// name) we just record its base and resolve the forwarder slots from the live module. On
/// Linux LD_PRELOAD the loader bound the game's steam_api imports to *us* and the original is
/// not mapped under its own name, so we find it on disk and load it ourselves.
pub fn locateAlreadyLoaded(gpa: std.mem.Allocator) void {
    if (loadedBase(platform.steam_api_module)) |base| {
        base_handle = base;
        proxy_exports.initFromLoadedModule(platform.steam_api_module ++ ".so");
        return;
    }
    if (builtin.target.os.tag == .linux) loadOriginalByGlob(gpa);
}

/// Linux LD_PRELOAD fallback: locate `libsteam_api.so` on disk, bitness-checked, and load it
/// to back the forwarder stubs. Checks the working directory first (the usual install
/// layout), then sweeps the tree for the first matching candidate.
fn loadOriginalByGlob(gpa: std.mem.Allocator) void {
    const io = std.Options.debug_io;
    const lib_name = platform.steam_api_module ++ ".so"; // "libsteam_api.so"

    if (tryLoadOriginal(io, gpa, lib_name)) return;

    var dir = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(gpa) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, lib_name)) continue;
        if (tryLoadOriginal(io, gpa, entry.path)) return;
    }
    logger.err("hook mode: original '{s}' not found on disk", .{ .src = @src(), .args = .{lib_name} });
}

/// Bitness-check the candidate at `rel_path`; if it matches this process, load it (a real
/// `dlopen`), record its base, and fill the forwarder slots. Returns true on success.
fn tryLoadOriginal(io: std.Io, gpa: std.mem.Allocator, rel_path: []const u8) bool {
    if (!bitnessMatches(io, rel_path)) return false;
    const path_z = dlopenPath(gpa, rel_path) catch return false;
    defer gpa.free(path_z);
    const handle = proxy_exports.loadOriginal(path_z.ptr) orelse return false;
    base_handle = lib.baseHandle(handle);
    logger.info("hook mode: loaded original library '{s}'", .{ .src = @src(), .args = .{rel_path} });
    return true;
}

/// `rel_path` in the form that makes `dlopen` open that file. For a bare name, `dlopen`
/// searches only the library path, not the working directory, so a bare name gets `./`.
fn dlopenPath(gpa: std.mem.Allocator, rel_path: []const u8) ![:0]u8 {
    if (std.mem.findScalar(u8, rel_path, '/') != null) return gpa.dupeSentinel(u8, rel_path, 0);
    return std.mem.concatWithSentinel(gpa, u8, &.{ "./", rel_path }, 0);
}

test "dlopenPath points a bare name at the working directory" {
    const gpa = std.testing.allocator;
    const bare = try dlopenPath(gpa, "libsteam_api.so");
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("./libsteam_api.so", bare);
    const nested = try dlopenPath(gpa, "bin/libsteam_api.so");
    defer gpa.free(nested);
    try std.testing.expectEqualStrings("bin/libsteam_api.so", nested);
}

/// Whether the shared object at `rel_path` is built for this process's bitness — only its
/// ELF header is read, so a wrong-architecture sibling is skipped without a load attempt.
fn bitnessMatches(io: std.Io, rel_path: []const u8) bool {
    var buf: [64]u8 = undefined;
    const header = std.Io.Dir.cwd().readFile(io, rel_path, &buf) catch return false;
    const want: lib.Bitness = if (platform.is_64) .bits64 else .bits32;
    return (lib.imageBitness(header) orelse return false) == want;
}

/// Release the proxy-loaded library, if any.
pub fn unload() void {
    if (dyn_lib) |*dl| {
        dl.close();
        dyn_lib = null;
    }
    base_handle = null;
}

/// The base address of the just-opened `dyn_lib`. On Windows the `HMODULE` already *is*
/// the image base; on Linux a `dlopen` handle is opaque, so resolve via the loaded module
/// table by the original's filename stem.
fn resolveBase() ?*anyopaque {
    if (builtin.target.os.tag == .windows) {
        return if (dyn_lib) |dl| dl.handle else null;
    }
    return loadedBase(platform.steam_api_module ++ "_o");
}

/// The base address of the loaded module `name`. `getModuleHandle` already returns a base, so
/// it must not go through `baseHandle`, which takes a `dlopen` handle: on Linux that would read
/// the ELF header's first bytes as the base, and a scan of the image then crashes.
fn loadedBase(name: []const u8) ?*anyopaque {
    return lib.getModuleHandle(name);
}

// ─── tests ──────────────────────────────────────────────────────────────────

test "loadedBase points at the image header of a loaded module" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const base: [*]const u8 = @ptrCast(loadedBase("libc") orelse return error.SkipZigTest);
    try std.testing.expectEqualSlices(u8, "\x7fELF", base[0..4]);
}

test "detectHookMode: the test binary is not the proxied module, so it reads as hook mode" {
    // No self handle is set, so the running test binary resolves as the module; its stem is
    // not "steam_api*", so detection must report hook mode.
    try std.testing.expect(detectHookMode());
    try std.testing.expect(isHookMode());
}
