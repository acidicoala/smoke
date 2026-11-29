//! Windows-host half of `steam_control`: find and stop a game's processes, read a process's
//! loaded modules, and launch a Steam URL. Hand-written Win32 bindings (the harness avoids
//! `std.os.windows` for these). Imported only on a Windows host — every reference from
//! `steam_control.zig` sits behind a comptime `is_windows` branch.

const std = @import("std");
const Io = std.Io;

const DWORD = u32;
const HANDLE = *anyopaque;
const BOOL = i32;

const TH32CS_SNAPPROCESS: DWORD = 0x2;
const TH32CS_SNAPMODULE: DWORD = 0x8;
const TH32CS_SNAPMODULE32: DWORD = 0x10;
const PROCESS_TERMINATE: DWORD = 0x1;
const SYNCHRONIZE: DWORD = 0x0010_0000;
const STILL_ACTIVE: DWORD = 259;
const SW_SHOWNORMAL: i32 = 1;
const invalid_handle: HANDLE = @ptrFromInt(std.math.maxInt(usize));

const PROCESSENTRY32W = extern struct {
    dwSize: DWORD,
    cntUsage: DWORD,
    th32ProcessID: DWORD,
    th32DefaultHeapID: usize,
    th32ModuleID: DWORD,
    cntThreads: DWORD,
    th32ParentProcessID: DWORD,
    pcPriClassBase: i32,
    dwFlags: DWORD,
    szExeFile: [260]u16,
};

const MODULEENTRY32W = extern struct {
    dwSize: DWORD,
    th32ModuleID: DWORD,
    th32ProcessID: DWORD,
    GlblcntUsage: DWORD,
    ProccntUsage: DWORD,
    modBaseAddr: usize,
    modBaseSize: DWORD,
    hModule: usize,
    szModule: [256]u16,
    szExePath: [260]u16,
};

extern "kernel32" fn CreateToolhelp32Snapshot(flags: DWORD, pid: DWORD) callconv(.winapi) HANDLE;
extern "kernel32" fn Process32FirstW(snap: HANDLE, e: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn Process32NextW(snap: HANDLE, e: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn Module32FirstW(snap: HANDLE, e: *MODULEENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn Module32NextW(snap: HANDLE, e: *MODULEENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn OpenProcess(access: DWORD, inherit: BOOL, pid: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *DWORD) callconv(.winapi) BOOL;
extern "shell32" fn ShellExecuteW(hwnd: ?HANDLE, op: ?[*:0]const u16, file: [*:0]const u16, params: ?[*:0]const u16, dir: ?[*:0]const u16, show: i32) callconv(.winapi) ?HANDLE;

fn wideToUtf8(arena: std.mem.Allocator, w: []const u16) ![]u8 {
    const len = std.mem.findScalar(u16, w, 0) orelse w.len;
    return std.unicode.utf16LeToUtf8Alloc(arena, w[0..len]);
}

/// The process ids of the game installed in `game_dir`. On Windows a native game runs its own
/// executable, so match a process by its executable name against `exe_names` (no Proton name
/// truncation here). `game_dir` is unused; the name is enough to identify a native game.
pub fn gamePids(arena: std.mem.Allocator, io: Io, game_dir: []const u8, exe_names: []const []const u8) ![]u32 {
    _ = io;
    _ = game_dir;
    var found: std.ArrayList(u32) = .empty;
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == invalid_handle) return found.toOwnedSlice(arena);
    defer _ = CloseHandle(snap);

    var e: PROCESSENTRY32W = undefined;
    e.dwSize = @sizeOf(PROCESSENTRY32W);
    var ok = Process32FirstW(snap, &e);
    while (ok != 0) : (ok = Process32NextW(snap, &e)) {
        const name = try wideToUtf8(arena, &e.szExeFile);
        for (exe_names) |want| {
            if (std.ascii.eqlIgnoreCase(name, std.Io.Dir.path.basename(want))) {
                try found.append(arena, e.th32ProcessID);
                break;
            }
        }
    }
    return found.toOwnedSlice(arena);
}

/// Every process whose executable name is exactly `name` (case-insensitive).
pub fn pidsNamed(arena: std.mem.Allocator, io: Io, name: []const u8) ![]u32 {
    _ = io;
    var found: std.ArrayList(u32) = .empty;
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == invalid_handle) return found.toOwnedSlice(arena);
    defer _ = CloseHandle(snap);

    var e: PROCESSENTRY32W = undefined;
    e.dwSize = @sizeOf(PROCESSENTRY32W);
    var ok = Process32FirstW(snap, &e);
    while (ok != 0) : (ok = Process32NextW(snap, &e)) {
        const exe = try wideToUtf8(arena, &e.szExeFile);
        if (std.ascii.eqlIgnoreCase(exe, name)) try found.append(arena, e.th32ProcessID);
    }
    return found.toOwnedSlice(arena);
}

/// The libraries in `pid`'s memory that show how the run went: smoke, the Steamworks library,
/// and the Steam overlay. Uses a 32-bit-aware module snapshot, so it sees a 32-bit game's
/// modules even from a 64-bit host (a 64-bit `tasklist` does not).
pub fn mappedLibraries(arena: std.mem.Allocator, io: Io, pid: u32) ![]const []const u8 {
    _ = io;
    var found: std.ArrayList([]const u8) = .empty;
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
    if (snap == invalid_handle) return found.toOwnedSlice(arena);
    defer _ = CloseHandle(snap);

    var e: MODULEENTRY32W = undefined;
    e.dwSize = @sizeOf(MODULEENTRY32W);
    var ok = Module32FirstW(snap, &e);
    while (ok != 0) : (ok = Module32NextW(snap, &e)) {
        const base = try wideToUtf8(arena, &e.szModule);
        const wanted = for ([_][]const u8{ "smoke", "steam_api", "lsteamclient", "gameoverlayrenderer" }) |part| {
            if (std.ascii.findIgnoreCase(base, part) != null) break true;
        } else false;
        if (!wanted) continue;
        const path = try wideToUtf8(arena, &e.szExePath);
        for (found.items) |f| {
            if (std.mem.eql(u8, f, path)) break;
        } else try found.append(arena, path);
    }
    return found.toOwnedSlice(arena);
}

/// Ask `pids` to exit, and wait briefly for them to go.
pub fn stopPids(arena: std.mem.Allocator, io: Io, pids: []const u32) !void {
    _ = arena;
    for (pids) |pid| {
        const h = OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE, 0, pid) orelse continue;
        defer _ = CloseHandle(h);
        _ = TerminateProcess(h, 1);
    }
    for (0..10) |_| {
        if (!anyAlive(pids)) return;
        try io.sleep(.fromMilliseconds(500), .awake);
    }
}

fn anyAlive(pids: []const u32) bool {
    for (pids) |pid| {
        const h = OpenProcess(SYNCHRONIZE, 0, pid) orelse continue;
        defer _ = CloseHandle(h);
        var code: DWORD = 0;
        if (GetExitCodeProcess(h, &code) != 0 and code == STILL_ACTIVE) return true;
    }
    return false;
}

/// Ask the running Steam to start app `app_id`, as a click on Play does, through the registered
/// `steam://` URL handler.
pub fn launch(arena: std.mem.Allocator, io: Io, app_id: []const u8) !void {
    _ = io;
    const url = try arena.print("steam://rungameid/{s}", .{app_id});
    const url_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, url);
    const open_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, "open");
    _ = ShellExecuteW(null, open_w, url_w, null, null, SW_SHOWNORMAL);
}
