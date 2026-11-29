//! Lifecycle orchestration: init / post-init / shutdown, plus AppID resolution.
//!
//! init runs under the loader lock (DllMain / `.init_array`): it parses config, stands up
//! logging, detects proxy vs hook mode, loads (or locates) the original library, and arms
//! the steamclient lib-load listener. The interface interception itself is driven from
//! that listener (see steam/client.zig) once steamclient maps.

const std = @import("std");
const builtin = @import("builtin");
const pouch = @import("pouch");
const logger = pouch.logger;
const util = pouch.util;
const win = pouch.win;

const core = @import("smoke");
const config = core.config;
const globals = core.globals;
const original = @import("original.zig");
const paths = core.paths;
const platform = @import("platform.zig");
const types = core.types;

pub const project_name = globals.project_name;
pub const project_version = globals.project_version;
pub const build_identity = globals.build_identity;

var initialized = false;

/// The process-lifetime allocator for init-time, never-freed allocations.
pub const allocator = core.runtime.allocator;

pub fn init(self_handle: ?*anyopaque) void {
    if (initialized) return;
    initialized = true;

    globals.init(self_handle);

    const arena = allocator();

    config.load(arena, paths.configPath(arena) catch project_name ++ ".config.zon");

    if (config.get().logging) {
        logger.setConsoleEnabled(true);
        const log_path = paths.logPath(arena) catch project_name ++ ".log.jsonl";
        logger.initFile(.{ .path = log_path, .format = .jsonl }) catch |e| {
            logger.warn("log file {s} not opened: {t}", .{ .src = @src(), .args = .{ log_path, e } });
        };
    }

    logger.info("{s} {s} initializing [{d}-bit]", .{
        .src = @src(),
        .args = .{ project_name, build_identity, platform.bitness },
    });

    if (builtin.target.os.tag == .windows) checkSelfDuplicates(arena);

    if (original.detectHookMode()) {
        logger.info("detected hook mode", .{ .src = @src() });
        original.locateAlreadyLoaded(arena);
    } else {
        logger.info("detected proxy mode", .{ .src = @src() });
        original.loadProxy(arena) catch |e| {
            logger.err("failed to load original library: {t}", .{ .src = @src(), .args = .{e} });
        };
    }

    @import("steam/client.zig").armListener(arena) catch |e| {
        logger.err("failed to arm steamclient listener: {t}", .{ .src = @src(), .args = .{e} });
    };

    logger.info("initialization complete", .{ .src = @src() });
}

fn checkSelfDuplicates(gpa: std.mem.Allocator) void {
    var out: [8]*anyopaque = undefined;
    const n = win.duplicateModules(gpa, globals.selfHandle(), project_name, &out) catch return;
    if (n > 0) {
        logger.warn("{d} duplicate {s} module(s) detected in this process", .{
            .src = @src(),
            .args = .{ n, project_name },
        });
    }
}

/// Work that must not run inside DllMain (new threads, HTTP) — invoked once the loader
/// lock is released (from the first CreateInterface call). Spawns a detached thread for the
/// best-effort update check; skipped in debug builds to avoid network noise while developing.
pub fn postInit() void {
    if (builtin.mode == .debug) return;
    const thread = std.Thread.spawn(.{}, updateCheckThread, .{}) catch |e| {
        logger.debug("update-check thread spawn failed: {t}", .{ .src = @src(), .args = .{e} });
        return;
    };
    thread.detach();
}

fn updateCheckThread() void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    @import("update.zig").check(arena.allocator());
}

pub fn shutdown() void {
    if (!initialized) return;
    @import("steam/client.zig").disarmListener();
    @import("steam/interfaces.zig").unhookAll();
    original.unload();
    logger.deinit();
    initialized = false;
}

/// The host's Steam AppID: the `SteamAppId` env var first, then ISteamUtils::GetAppID.
/// Cached after the first successful resolution.
pub fn getAppId() types.AppId {
    const cached = @atomicLoad(types.AppId, &cached_app_id, .monotonic);
    if (cached != 0) return cached;

    // Which source answered is worth a record: `SteamAppId` is set by Steam for a game it
    // launches, so the steamclient fallback only runs when something else loads the proxy.
    // Without this line a log cannot tell the two apart. Both branches cache, so each is
    // logged once per process.
    if (appIdFromEnv()) |id| {
        @atomicStore(types.AppId, &cached_app_id, id, .monotonic);
        logger.info("app id {d} resolved from the SteamAppId environment variable", .{ .src = @src(), .args = .{id} });
        return id;
    }

    if (@import("steam/client.zig").appIdFromSteamClient()) |id| {
        @atomicStore(types.AppId, &cached_app_id, id, .monotonic);
        logger.info("app id {d} resolved through steamclient", .{ .src = @src(), .args = .{id} });
        return id;
    }

    return 0;
}

var cached_app_id: types.AppId = 0;

fn appIdFromEnv() ?types.AppId {
    const raw = (util.getEnv(allocator(), "SteamAppId") catch return null) orelse return null;
    defer allocator().free(raw);
    return std.fmt.parseInt(types.AppId, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null;
}
