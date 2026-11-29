//! Process-wide identity set once at load: the self module handle, plus the
//! compile-time project name/version the rest of the code speaks in. The version
//! values come from build.zig, which reads them from build.zig.zon and injects them.

const build_options = @import("build_options");

pub const project_name = "smoke";

/// The release version (plain semver), owned by build.zig.zon and injected by build.zig. The
/// update check compares against this; the schema `version` field in the config is unrelated.
pub const project_version = build_options.version;

/// The build-identity string smoke reports in its log banner: the version plus the short git
/// commit (`.dirty` on an uncommitted tree), or the plain version for a container/release build.
pub const build_identity = build_options.build_identity;

var self_module_handle: ?*anyopaque = null;

pub fn init(handle: ?*anyopaque) void {
    self_module_handle = handle;
}

pub fn selfHandle() ?*anyopaque {
    return self_module_handle;
}
