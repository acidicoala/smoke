//! The `log` mode: find smoke's log, and print its timeline or the validation checklist.

const std = @import("std");
const Io = std.Io;

const discovery = @import("discovery.zig");
const files = @import("files.zig");
const install = @import("install.zig");

const exists = files.exists;
const isSmoke = files.isSmoke;
const hook_libs = install.hook_libs;
const Target = discovery.Target;

const max_log_bytes = 256 * 1024 * 1024;
const log_name = "smoke.log.jsonl";
const lnav_format = "tools/lnav/smoke_log.json";

/// Where smoke can write its log: the game's working directory in hook mode, and beside each
/// proxy in proxy mode.
pub fn logPaths(arena: std.mem.Allocator, targets: []const Target, game_dir: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(arena, try std.Io.Dir.path.join(arena, &.{ game_dir, log_name }));
    for (targets) |t| {
        const path = try std.Io.Dir.path.join(arena, &.{ t.dir, log_name });
        for (paths.items) |p| {
            if (std.mem.eql(u8, p, path)) break;
        } else try paths.append(arena, path);
    }
    return paths.toOwnedSlice(arena);
}

pub fn anyLogContains(arena: std.mem.Allocator, io: Io, paths: []const []const u8, needle: []const u8) !bool {
    for (paths) |path| {
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_log_bytes)) catch continue;
        defer arena.free(bytes);
        if (std.mem.find(u8, bytes, needle) != null) return true;
    }
    return false;
}

/// One line of `smoke.log.jsonl`. Unknown fields (the optional `ctx` object) are ignored.
const Record = struct {
    ts: []const u8 = "",
    level: []const u8 = "",
    src: []const u8 = "",
    msg: []const u8 = "",
    tid: u64 = 0,
};

/// What `runLog` prints: the log as a timeline, or the validation checklist.
pub const Report = enum { timeline, check };

pub fn runLog(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    targets: []const Target,
    game_dir: []const u8,
    report: Report,
) !void {
    // Hook mode writes to the game's working directory, proxy mode beside each installed
    // proxy — so look in both rather than making the reader remember which mode ran.
    const paths = try logPaths(arena, targets, game_dir);

    var shown: usize = 0;
    for (paths) |path| {
        if (!exists(io, path)) continue;
        shown += 1;

        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_log_bytes));
        const records = try parseRecords(arena, bytes);
        try out.print("log      {s}  ({d} records)\n\n", .{ path, records.len });
        switch (report) {
            .timeline => try renderTimeline(out, records),
            .check => try renderCheck(out, records),
        }
        try out.print("\n", .{});
    }

    if (shown == 0) {
        // Nothing to read is a state worth explaining, not an error: the reason is always
        // one of a short list, and every part of it is already on disk to be checked.
        try reportNoLog(out, arena, io, targets, game_dir, paths);
        return;
    }

    try out.print("lnav\n", .{});
    try out.print("    lnav -i {s}   # once — teaches lnav this schema\n", .{lnav_format});
    for (paths) |path| {
        if (exists(io, path)) try out.print("    lnav {s}\n", .{path});
    }
    try out.print("    ;SELECT src, msg, count(*) AS n FROM smoke_log GROUP BY src, msg ORDER BY n DESC\n", .{});
}

/// Why there is no log yet. Each slot answers it directly: smoke has to be the library in
/// place, its config has to enable logging, and the game has to have run since.
fn reportNoLog(
    out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    targets: []const Target,
    game_dir: []const u8,
    paths: []const []const u8,
) !void {
    try out.print("log      no {s} yet. Looked in:\n", .{log_name});
    for (paths) |p| try out.print("           {s}\n", .{p});

    // Each install gets its own answer. The log appears only when smoke is the library the
    // game loads, its config enables logging, and the game has run since the log was removed.
    try out.print("\nproxy\n", .{});
    var ready = false;
    for (targets) |t| {
        const installed = isSmoke(arena, io, t.path) catch false;
        const state = if (!installed)
            "genuine library in place"
        else switch (try configState(arena, io, t.dir)) {
            .missing => "smoke installed, but no smoke.config.zon, so logging is off by default",
            .off => "smoke installed, but `.logging` is not true in smoke.config.zon",
            .on => blk: {
                ready = true;
                break :blk "smoke installed, logging on";
            },
        };
        try out.print("         {s}  {s}\n", .{ t.dir, state });
    }

    try out.print("\nhook\n", .{});
    var hook_copies: usize = 0;
    for (hook_libs) |name| {
        if (exists(io, try std.Io.Dir.path.join(arena, &.{ game_dir, name }))) hook_copies += 1;
    }
    if (hook_copies == 0) {
        try out.print("         {s}  smoke not copied here\n", .{game_dir});
    } else {
        const state = switch (try configState(arena, io, game_dir)) {
            .missing => "smoke copied, but no smoke.config.zon, so logging is off by default",
            .off => "smoke copied, but `.logging` is not true in smoke.config.zon",
            .on => blk: {
                ready = true;
                break :blk "smoke copied, logging on — the Steam launch option must preload it";
            },
        };
        try out.print("         {s}  {s}\n", .{ game_dir, state });
    }

    try out.print("\nnext     ", .{});
    if (ready) {
        try out.print("launch the game, then run this again — smoke writes the log at startup,\n" ++
            "         so a missing one means it has not run since the log was last removed\n", .{});
    } else {
        try out.print("install with `proxy` or `hook`, launch the game, then run this again\n", .{});
    }
}

const ConfigState = enum { missing, off, on };

fn configState(arena: std.mem.Allocator, io: Io, dir: []const u8) !ConfigState {
    const path = try std.Io.Dir.path.join(arena, &.{ dir, "smoke.config.zon" });
    if (!exists(io, path)) return .missing;
    return if (try loggingEnabled(arena, io, path)) .on else .off;
}

/// Whether a config turns logging on. Read textually rather than parsed: the tool has no
/// ZON reader, and only this one field matters. Comments are stripped so a `//` line
/// mentioning the field cannot be mistaken for the setting.
fn loggingEnabled(arena: std.mem.Allocator, io: Io, path: []const u8) !bool {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch return false;
    return loggingEnabledIn(bytes);
}

fn loggingEnabledIn(bytes: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (it.next()) |raw| {
        const line = if (std.mem.find(u8, raw, "//")) |c| raw[0..c] else raw;
        if (std.mem.find(u8, line, ".logging") == null) continue;
        return std.mem.find(u8, line, "true") != null;
    }
    return false;
}

fn parseRecords(arena: std.mem.Allocator, bytes: []const u8) ![]Record {
    var out: std.ArrayList(Record) = .empty;
    var it = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const rec = std.json.parseFromSliceLeaky(Record, arena, trimmed, .{
            .ignore_unknown_fields = true,
        }) catch continue;
        try out.append(arena, rec);
    }
    return out.toOwnedSlice(arena);
}

/// The timeline, with consecutive identical records folded into one line. A stuck callback
/// writes thousands of them, and the fold is what makes that visible instead of endless.
fn renderTimeline(out: *Io.Writer, records: []const Record) !void {
    var i: usize = 0;
    while (i < records.len) {
        const r = records[i];
        var j = i + 1;
        while (j < records.len and same(r, records[j])) j += 1;

        try out.print("{s}  {s: <5}  {s: <22}  {s}\n", .{ clock(r.ts), r.level, r.src, r.msg });
        if (j - i > 1) {
            try out.print("              \u{2514}\u{2500} x{d} identical, {s} \u{2192} {s}, tid {d}\n", .{
                j - i, clock(r.ts), clock(records[j - 1].ts), r.tid,
            });
        }
        i = j;
    }
}

/// The run measured against what a runtime check expects to observe.
fn renderCheck(out: *Io.Writer, records: []const Record) !void {
    const banner = findPrefix(records, "smoke ");
    const mode = findPrefix(records, "detected ");
    const forwarding = findPrefix(records, "proxy exports: resolved ");
    const detoured = findContains(records, "CreateInterface detoured");
    const appid = findContains(records, "app id ");
    const dlc = findContains(records, "reported:");

    try mark(out, .of(banner != null), "banner", banner orelse "no init record — smoke never loaded");
    try mark(out, .of(mode != null), "mode", mode orelse "not recorded");
    // Informational only. smoke's list is a fixed snapshot of one SDK, so it is normally a
    // superset of a given library's exports; the surplus slots are names that library never
    // had, which no game linked against it can import. A shortfall the other way is what
    // breaks a game, and `proxy` refuses that before installing.
    try mark(out, .pass, "forwarding", forwarding orelse "not recorded");
    try mark(out, .of(detoured != null), "interception", detoured orelse "CreateInterface never detoured");
    try mark(out, .of(appid != null), "app id", appid orelse "never resolved — every unlock decision keyed off 0");

    var hooks: usize = 0;
    for (records) |r| {
        if (std.mem.startsWith(u8, r.msg, "hooked ")) hooks += 1;
    }
    if (hooks == 0) {
        try mark(out, .fail, "unlock hooks", "no interface vtable was hooked");
    } else {
        var buf: [64]u8 = undefined;
        try mark(out, .pass, "unlock hooks", try std.mem.print(&buf, "{d} vtable entries swapped", .{hooks}));
    }

    if (dlc) |d| {
        try mark(out, .pass, "dlc queried", d);

        // The payoff: a decision where Steam said not-owned and smoke reported owned. Without
        // one, the run proves interception works but never exercised an actual unlock.
        var flipped: usize = 0;
        for (records) |r| {
            if (std.mem.find(u8, r.msg, "steam: false, reported: true") != null) flipped += 1;
        }
        if (flipped == 0) {
            try out.print("  -  {s: <14} {s}\n", .{
                "unlock effect",
                "every DLC was already owned — nothing for smoke to override",
            });
        } else {
            var buf: [80]u8 = undefined;
            try mark(out, .pass, "unlock effect", try std.mem.print(
                &buf,
                "{d} decision(s) flipped from not-owned to owned",
                .{flipped},
            ));
        }
    } else {
        try out.print("  -  {s: <14} {s}\n", .{
            "dlc queried",
            "no unlock decision recorded — reach a screen that lists DLC, then re-run",
        });
    }
}

/// Whether a checklist line passed.
const Outcome = enum {
    pass,
    fail,

    fn of(ok: bool) Outcome {
        return if (ok) .pass else .fail;
    }
};

fn mark(out: *Io.Writer, outcome: Outcome, name: []const u8, detail: []const u8) !void {
    try out.print("  {s}  {s: <14} {s}\n", .{ if (outcome == .pass) "\u{2713}" else "\u{2717}", name, detail });
}

fn findPrefix(records: []const Record, prefix: []const u8) ?[]const u8 {
    for (records) |r| {
        if (std.mem.startsWith(u8, r.msg, prefix)) return r.msg;
    }
    return null;
}

fn findContains(records: []const Record, needle: []const u8) ?[]const u8 {
    for (records) |r| {
        if (std.mem.find(u8, r.msg, needle) != null) return r.msg;
    }
    return null;
}

pub fn same(a: Record, b: Record) bool {
    return std.mem.eql(u8, a.msg, b.msg) and
        std.mem.eql(u8, a.src, b.src) and
        std.mem.eql(u8, a.level, b.level);
}

/// The wall-clock part of an ISO timestamp (`2026-08-30T21:15:02.114Z` -> `21:15:02.114`).
fn clock(ts: []const u8) []const u8 {
    if (ts.len < 23 or ts[10] != 'T') return ts;
    return ts[11..23];
}

test "loggingEnabledIn reads the setting, not a comment mentioning it" {
    try std.testing.expect(loggingEnabledIn(".{ .version = 4, .logging = true }"));
    try std.testing.expect(!loggingEnabledIn(".{ .version = 4, .logging = false }"));
    // smoke's own default is off, so an absent field must not read as enabled.
    try std.testing.expect(!loggingEnabledIn(".{ .version = 4 }"));

    // The shipped sample comments the field's meaning right above it.
    try std.testing.expect(loggingEnabledIn(
        \\.{
        \\    // Write a smoke.log.jsonl next to the proxy. Off by default.
        \\    .logging = true,
        \\}
    ));
    // A commented-out setting is not a setting.
    try std.testing.expect(!loggingEnabledIn(
        \\.{
        \\    // .logging = true,
        \\    .version = 4,
        \\}
    ));
}

test "clock trims an ISO timestamp to wall time, and leaves odd input alone" {
    try std.testing.expectEqualStrings("21:15:02.114", clock("2026-08-30T21:15:02.114Z"));
    try std.testing.expectEqualStrings("", clock(""));
    try std.testing.expectEqualStrings("not-a-timestamp", clock("not-a-timestamp"));
}

test "records fold only when level, src, and message all match" {
    const a: Record = .{ .level = "info", .src = "client.zig:60", .msg = "steamclient loaded" };
    try std.testing.expect(same(a, a));
    try std.testing.expect(!same(a, .{ .level = "warn", .src = a.src, .msg = a.msg }));
    try std.testing.expect(!same(a, .{ .level = a.level, .src = "other.zig:1", .msg = a.msg }));
    try std.testing.expect(!same(a, .{ .level = a.level, .src = a.src, .msg = "different" }));
}

test "parseRecords skips blank and malformed lines, keeping the rest" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const recs = try parseRecords(arena.allocator(),
        \\{"ts":"2026-08-30T21:15:02.114Z","level":"info","src":"a.zig:1","tid":7,"msg":"first"}
        \\
        \\not json at all
        \\{"ts":"2026-08-30T21:15:02.115Z","level":"warn","src":"b.zig:2","tid":7,"msg":"second","ctx":{"k":1}}
    );

    try std.testing.expectEqual(@as(usize, 2), recs.len);
    try std.testing.expectEqualStrings("first", recs[0].msg);
    // The optional `ctx` object must not stop a record parsing.
    try std.testing.expectEqualStrings("second", recs[1].msg);
    try std.testing.expectEqualStrings("warn", recs[1].level);
}

test "the checklist finds its markers by prefix and substring" {
    const recs = [_]Record{
        .{ .msg = "smoke v5.0.0 initializing [64-bit]" },
        .{ .msg = "detected proxy mode" },
        .{ .msg = "steamclient: CreateInterface detoured" },
    };
    try std.testing.expect(findPrefix(&recs, "smoke v") != null);
    try std.testing.expect(findPrefix(&recs, "detected ") != null);
    try std.testing.expect(findContains(&recs, "CreateInterface detoured") != null);
    // A crashed run never reaches the detour, which is what the check must report.
    try std.testing.expectEqual(@as(?[]const u8, null), findContains(&recs, "reported:"));
    try std.testing.expectEqual(@as(?[]const u8, null), findPrefix(&recs, "hooked "));
}
