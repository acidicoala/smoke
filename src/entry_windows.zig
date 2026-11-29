//! Windows loader entry: bridges `DllMain` to `smoke.init` / `smoke.shutdown`.

const std = @import("std");
const pouch = @import("pouch");
const win = pouch.win;
const smoke = @import("smoke.zig");

const windows = std.os.windows;

const DLL_PROCESS_DETACH: windows.DWORD = 0;
const DLL_PROCESS_ATTACH: windows.DWORD = 1;

// zlinter-disable-next-line function_naming - the entry point name that Windows looks up
pub fn DllMain(
    hinst: windows.HINSTANCE,
    reason: windows.DWORD,
    reserved: ?windows.LPVOID,
) callconv(.winapi) windows.BOOL {
    _ = reserved;
    // The loader calls this on the game's thread, whose stack can be too small for the file
    // operations of init (config, log) and shutdown.
    switch (reason) {
        DLL_PROCESS_ATTACH => win.onLargeStack(hinst, struct {
            fn run(module: windows.HINSTANCE) void {
                smoke.init(@ptrCast(module));
            }
        }.run),
        DLL_PROCESS_DETACH => win.onLargeStack({}, struct {
            fn run(_: void) void {
                smoke.shutdown();
            }
        }.run),
        else => {},
    }
    return windows.BOOL.TRUE;
}
