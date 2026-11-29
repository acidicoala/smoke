//! smoke's core: the unlock decisions and their data sources, with no hooks, no export
//! forwarding, and no loader entry point. The proxy library builds on it, and so can any
//! project that installs its own hooks and asks the core for each answer.
//!
//! Each decision takes Steam's original answer, or a callback to the original function, and
//! returns smoke's answer. The config comes from `config.load` or is set through
//! `config.get()`.

pub const api = @import("api.zig");
pub const cache = @import("cache.zig");
pub const config = @import("config.zig");
pub const globals = @import("globals.zig");
pub const http = @import("http.zig");
pub const paths = @import("paths.zig");
pub const runtime = @import("runtime.zig");
pub const steam_apps = @import("steam_apps.zig");
pub const steam_inventory = @import("steam_inventory.zig");
pub const steam_user = @import("steam_user.zig");
pub const types = @import("types.zig");

test {
    _ = api;
    _ = cache;
    _ = config;
    _ = globals;
    _ = http;
    _ = paths;
    _ = runtime;
    _ = steam_apps;
    _ = steam_inventory;
    _ = steam_user;
    _ = types;
}
