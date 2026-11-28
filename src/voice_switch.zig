//! The switches for voice readout of Claude's replies. The voice daemon
//! (~/.claude/tts/, not part of Cadre) stays quiet while the `off` file is
//! there, and quiet for terminal N while `muted/<N>` is (N = the pane's
//! CADRE_SESSION_ID, its `persist_index`, which Claude Code's hooks inherit).
//! POST /stop on its port hushes what it is saying right away: all of it, or
//! with `?session=N` only what came from terminal N.

const std = @import("std");

const log = std.log.scoped(.voice);

const dir_in_home = ".claude/tts";
const stop_port: u16 = 47321;

/// Null when the daemon's folder isn't there (no voice to switch), else
/// whether voice is on.
pub fn isOn(home: []const u8) ?bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = pathOf(&buf, home, "") orelse return null;
    if (!exists(dir, "voice folder")) return null;
    return !exists(pathOf(&buf, home, "/off") orelse return true, "voice switch");
}

/// Turn voice on (remove the `off` file) or off (create it, then tell the
/// daemon to stop talking).
pub fn set(home: []const u8, on: bool) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = pathOf(&buf, home, "/off") orelse return;
    if (on) return remove(path);
    if (create(path)) stopSpeech(null);
}

/// Terminal `n`'s own switch is off.
pub fn isMuted(home: []const u8, n: usize) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return exists(mutedPath(&buf, home, n) orelse return false, "terminal voice switch");
}

/// Mute terminal `n` (and stop what it is saying), or let it talk again.
pub fn setMuted(home: []const u8, n: usize, muted: bool) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = mutedPath(&buf, home, n) orelse return;
    if (!muted) return remove(path);
    if (create(path)) stopSpeech(n);
}

fn pathOf(buf: []u8, home: []const u8, rest: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/" ++ dir_in_home ++ "{s}", .{ home, rest }) catch |err| {
        log.warn("voice switch path doesn't fit: {}", .{err});
        return null;
    };
}

fn mutedPath(buf: []u8, home: []const u8, n: usize) ?[]const u8 {
    var name: [32]u8 = undefined;
    const rest = std.fmt.bufPrint(&name, "/muted/{d}", .{n}) catch |err| {
        log.warn("terminal voice switch name doesn't fit: {}", .{err});
        return null;
    };
    return pathOf(buf, home, rest);
}

fn exists(path: []const u8, what: []const u8) bool {
    std.fs.accessAbsolute(path, .{}) catch |err| {
        if (err != error.FileNotFound) log.warn("can't read the {s}: {}", .{ what, err });
        return false;
    };
    return true;
}

fn remove(path: []const u8) void {
    std.fs.deleteFileAbsolute(path) catch |err| {
        if (err != error.FileNotFound) log.warn("failed to turn voice on: {}", .{err});
    };
}

/// Create the switch file at `path` (and its folder): true once it is there.
fn create(path: []const u8) bool {
    std.fs.cwd().makePath(std.fs.path.dirname(path) orelse return false) catch |err| {
        log.warn("failed to make the voice folder: {}", .{err});
        return false;
    };
    const file = std.fs.createFileAbsolute(path, .{}) catch |err| {
        log.warn("failed to turn voice off: {}", .{err});
        return false;
    };
    file.close();
    return true;
}

/// Tell the daemon to stop talking (only for terminal `session` when given),
/// from a thread of its own so a stuck daemon never holds the frame.
fn stopSpeech(session: ?usize) void {
    const thread = std.Thread.spawn(.{}, sendStop, .{session}) catch |err| {
        log.warn("failed to start the voice stop request: {}", .{err});
        return;
    };
    thread.detach();
}

/// The request is all the daemon needs: it answers before it acts, so the
/// reply isn't waited for.
fn sendStop(session: ?usize) void {
    var buf: [160]u8 = undefined;
    const request = stopRequest(&buf, session) catch |err| {
        log.warn("voice stop: request doesn't fit: {}", .{err});
        return;
    };
    const stream = std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, stop_port)) catch |err| {
        // Refused: the daemon isn't running, so nothing is playing.
        if (err != error.ConnectionRefused) log.warn("voice stop: failed to reach the daemon: {}", .{err});
        return;
    };
    defer stream.close();
    stream.writeAll(request) catch |err| {
        log.warn("voice stop: failed to send: {}", .{err});
    };
}

fn stopRequest(buf: []u8, session: ?usize) ![]const u8 {
    const head = "POST /stop";
    const tail = " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    if (session) |n| return std.fmt.bufPrint(buf, head ++ "?session={d}" ++ tail, .{n});
    return std.fmt.bufPrint(buf, head ++ tail, .{});
}

test "the off file switches voice off, and no folder means no switch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try tmp.dir.realpath(".", &buf);

    try std.testing.expectEqual(@as(?bool, null), isOn(home));
    try tmp.dir.makePath(dir_in_home);
    try std.testing.expectEqual(@as(?bool, true), isOn(home));
    try tmp.dir.writeFile(.{ .sub_path = dir_in_home ++ "/off", .data = "" });
    try std.testing.expectEqual(@as(?bool, false), isOn(home));
    set(home, true);
    try std.testing.expectEqual(@as(?bool, true), isOn(home));
}

test "a terminal is muted while its file is in muted/" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try tmp.dir.realpath(".", &buf);

    try std.testing.expect(!isMuted(home, 7));
    // Muting creates the file (here directly: setMuted would also ping the real daemon).
    try tmp.dir.makePath(dir_in_home ++ "/muted");
    try tmp.dir.writeFile(.{ .sub_path = dir_in_home ++ "/muted/7", .data = "" });
    try std.testing.expect(isMuted(home, 7));
    try std.testing.expect(!isMuted(home, 17));
    setMuted(home, 7, false);
    try std.testing.expect(!isMuted(home, 7));
}

test "the stop request names the terminal only when muting one" {
    var buf: [160]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try stopRequest(&buf, null), "POST /stop HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.startsWith(u8, try stopRequest(&buf, 12), "POST /stop?session=12 HTTP/1.1\r\n"));
}
