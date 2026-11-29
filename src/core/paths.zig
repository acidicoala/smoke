//! Filesystem locations relative to the loaded module (`kb::paths` equivalent): the self
//! directory and the derived log/config/cache paths. All paths are resolved from the self
//! module handle via `lib.moduleFileName`, so they sit next to the deployed proxy
//! rather than the host's working directory.

const std = @import("std");
const pouch = @import("pouch");
const lib = pouch.lib;

const globals = @import("globals.zig");

pub const Error = error{ SelfPathUnavailable, OutOfMemory };

// The proxy lives for the whole process and `moduleFileName` is a loader query made under
// the loader lock at init, so the full self path is resolved once and cached here (in a
// process-lifetime allocator, outliving any caller arena) rather than re-queried per path.
var cached_self_path: ?[]const u8 = null;

/// The full on-disk path of this module, resolved once and cached for the process lifetime.
pub fn selfPath() Error![]const u8 {
    if (cached_self_path) |p| return p;
    const gpa = std.heap.page_allocator;
    const p = (lib.moduleFileName(gpa, globals.selfHandle()) catch
        return error.SelfPathUnavailable) orelse return error.SelfPathUnavailable;
    cached_self_path = p;
    return p;
}

/// The directory containing this module on disk, owned by `gpa`.
pub fn selfDir(gpa: std.mem.Allocator) Error![]u8 {
    return gpa.dupe(u8, std.Io.Dir.path.dirname(try selfPath()) orelse ".") catch error.OutOfMemory;
}

/// Join the self directory with `name` (e.g. `"smoke.log.jsonl"`), owned by `gpa`. `dir`
/// borrows the cached self path, so no separate directory allocation is made.
pub fn inSelfDir(gpa: std.mem.Allocator, name: []const u8) Error![]u8 {
    const dir = std.Io.Dir.path.dirname(try selfPath()) orelse ".";
    return std.Io.Dir.path.join(gpa, &.{ dir, name }) catch error.OutOfMemory;
}

/// Path of the log file (`selfDir / "<project>.log.jsonl"`), owned by `gpa`.
pub fn logPath(gpa: std.mem.Allocator) Error![]u8 {
    return inSelfDir(gpa, globals.project_name ++ ".log.jsonl");
}

/// Path of the config file (`selfDir / "<project>.config.zon"`), owned by `gpa`.
pub fn configPath(gpa: std.mem.Allocator) Error![]u8 {
    return inSelfDir(gpa, globals.project_name ++ ".config.zon");
}

/// The on-disk cache directory (`selfDir / "cache"`), owned by `gpa`. Does not create it.
pub fn cacheDir(gpa: std.mem.Allocator) Error![]u8 {
    return inSelfDir(gpa, "cache");
}

// ─── tests ──────────────────────────────────────────────────────────────────
// With no self handle set, pouch resolves the running test binary as the module, so the
// derived paths sit next to it — enough to exercise the join/suffix logic on every target.

test "selfDir resolves an absolute directory for the running module" {
    const gpa = std.testing.allocator;
    const dir = try selfDir(gpa);
    defer gpa.free(dir);
    try std.testing.expect(dir.len > 0);
    try std.testing.expect(std.Io.Dir.path.isAbsolute(dir));
}

test "logPath / configPath append the project filenames under the self dir" {
    const gpa = std.testing.allocator;

    const dir = try selfDir(gpa);
    defer gpa.free(dir);

    const log = try logPath(gpa);
    defer gpa.free(log);
    try std.testing.expect(std.mem.startsWith(u8, log, dir));
    try std.testing.expect(std.mem.endsWith(u8, log, "smoke.log.jsonl"));

    const cfg = try configPath(gpa);
    defer gpa.free(cfg);
    try std.testing.expect(std.mem.endsWith(u8, cfg, "smoke.config.zon"));
}
