// Keeps Cadre out of App Nap. macOS naps an app whose windows have all been
// covered for a minute or so: every thread drops to background priority, and
// on a busy machine the frame loop then barely runs, so a spawn or reveal
// asked for over the control socket (Cadre Dispatch, cadre-mcp) waits until
// the window is shown again (14 s, seen on 2026-12-08). An activity held for
// the app's whole life opts it out; the Mac can still sleep when idle.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.app_nap);

/// Once, at startup.
pub fn disable() void {
    Impl.disable();
}

const Impl = if (builtin.os.tag == .macos) struct {
    const objc = @import("objc.zig");

    /// NSActivityUserInitiatedAllowingIdleSystemSleep.
    const activity_options: u64 = 0x00EFFFFF;

    fn disable() void {
        const pool = objc.Pool.push();
        defer pool.pop();
        const info = objc.send(objc.Id, objc.cls("NSProcessInfo"), "processInfo", .{});
        const reason = objc.string("Answering control requests while its windows are covered");
        const activity = objc.send(objc.Id, info, "beginActivityWithOptions:reason:", .{ activity_options, reason }) orelse {
            log.warn("App Nap not disabled: no activity", .{});
            return;
        };
        // Kept for good: the activity ends when this object is released.
        _ = objc.send(objc.Id, activity, "retain", .{});
        log.info("App Nap disabled", .{});
    }
} else struct {
    fn disable() void {}
};
