//! The switches for voice readout of Claude's replies. The voice daemon
//! (~/.claude/tts/, not part of Cadre) decides per reply from terminal N (the
//! pane's CADRE_SESSION_ID, its `persist_index`, which Claude Code's hooks
//! inherit): it talks while `unmuted/<N>` is there, else stays quiet while
//! `off` or `muted/<N>` is, else talks. POST /stop on its port hushes what it
//! is saying right away: all of it, or with `?session=N` only terminal N.

const std = @import("std");

const log = std.log.scoped(.voice);

const dir_in_home = ".claude/tts";
const stop_port: u16 = 47321;

/// What a terminal does with Claude's replies: talks, is quiet because voice
/// is off everywhere, or is quiet by its own switch.
pub const Voice = enum { on, silenced, muted };

pub fn voiceOf(off: bool, muted: bool, unmuted: bool) Voice {
    if (unmuted) return .on;
    if (muted) return .muted;
    return if (off) .silenced else .on;
}

/// Null when the daemon's folder isn't there (no voice to switch), else
/// whether the `off` file is absent.
pub fn isOn(home: []const u8) ?bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = pathOf(&buf, home, "") orelse return null;
    if (!exists(dir, "voice folder")) return null;
    return !exists(pathOf(&buf, home, "/off") orelse return true, "voice switch");
}

/// Every terminal talks (remove `off` and every `muted/*`), or none does
/// (create `off`, remove every `unmuted/*`, then tell the daemon to stop).
pub fn set(home: []const u8, on: bool) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = pathOf(&buf, home, "/off") orelse return;
    if (on) {
        remove(path);
        return clear(home, "/muted");
    }
    if (!create(path)) return;
    clear(home, "/unmuted");
    stopSpeech(null);
}

pub fn voiceOfTerminal(home: []const u8, n: usize, off: bool) Voice {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const muted = exists(terminalPath(&buf, home, "muted", n) orelse return .on, "terminal voice switch");
    const unmuted = exists(terminalPath(&buf, home, "unmuted", n) orelse return .on, "terminal voice switch");
    return voiceOf(off, muted, unmuted);
}

/// Let terminal `n` talk, even while voice is off everywhere, or hush it
/// (and stop what it is saying).
pub fn setTerminal(home: []const u8, n: usize, on: bool) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (on) {
        remove(terminalPath(&buf, home, "muted", n) orelse return);
        if (isOn(home) == false) _ = create(terminalPath(&buf, home, "unmuted", n) orelse return);
        return;
    }
    remove(terminalPath(&buf, home, "unmuted", n) orelse return);
    if (create(terminalPath(&buf, home, "muted", n) orelse return)) stopSpeech(n);
}

/// Terminal `n` closed: a later terminal can get `n`, and must start out
/// following the global switch.
pub fn forget(home: []const u8, n: usize) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    remove(terminalPath(&buf, home, "muted", n) orelse return);
    remove(terminalPath(&buf, home, "unmuted", n) orelse return);
}

fn pathOf(buf: []u8, home: []const u8, rest: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/" ++ dir_in_home ++ "{s}", .{ home, rest }) catch |err| {
        log.warn("voice switch path doesn't fit: {}", .{err});
        return null;
    };
}

fn terminalPath(buf: []u8, home: []const u8, folder: []const u8, n: usize) ?[]const u8 {
    var name: [32]u8 = undefined;
    const rest = std.fmt.bufPrint(&name, "/{s}/{d}", .{ folder, n }) catch |err| {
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
        if (err != error.FileNotFound) log.warn("failed to remove voice switch {s}: {}", .{ path, err });
    };
}

/// Remove every terminal's file in `folder` (the folder goes with them).
fn clear(home: []const u8, folder: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = pathOf(&buf, home, folder) orelse return;
    std.fs.deleteTreeAbsolute(path) catch |err| {
        log.warn("failed to clear voice switches in {s}: {}", .{ path, err });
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

test "unmuted/<N> talks through off; muted/<N> or off hushes; else it talks" {
    try std.testing.expectEqual(Voice.on, voiceOf(false, false, false));
    try std.testing.expectEqual(Voice.silenced, voiceOf(true, false, false));
    try std.testing.expectEqual(Voice.muted, voiceOf(false, true, false));
    try std.testing.expectEqual(Voice.muted, voiceOf(true, true, false));
    try std.testing.expectEqual(Voice.on, voiceOf(true, false, true));
}

test "switching a terminal on while voice is off everywhere lets it talk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try tmp.dir.realpath(".", &buf);

    // Hushing creates the files here directly: the functions would also ping the real daemon.
    try tmp.dir.makePath(dir_in_home ++ "/muted");
    try tmp.dir.writeFile(.{ .sub_path = dir_in_home ++ "/muted/7", .data = "" });
    try std.testing.expectEqual(Voice.muted, voiceOfTerminal(home, 7, false));
    try std.testing.expectEqual(Voice.on, voiceOfTerminal(home, 17, false));
    setTerminal(home, 7, true); // voice on everywhere: dropping the mute is enough
    try std.testing.expectEqual(Voice.on, voiceOfTerminal(home, 7, false));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(dir_in_home ++ "/unmuted/7", .{}));

    try tmp.dir.writeFile(.{ .sub_path = dir_in_home ++ "/off", .data = "" });
    try tmp.dir.writeFile(.{ .sub_path = dir_in_home ++ "/muted/3", .data = "" });
    try std.testing.expectEqual(Voice.silenced, voiceOfTerminal(home, 7, true));
    setTerminal(home, 7, true); // voice off everywhere: it needs unmuted/7
    try std.testing.expectEqual(Voice.on, voiceOfTerminal(home, 7, true));

    set(home, true); // everyone talks: off and every muted/* go
    try std.testing.expectEqual(@as(?bool, true), isOn(home));
    try std.testing.expectEqual(Voice.on, voiceOfTerminal(home, 3, false));
    forget(home, 7);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(dir_in_home ++ "/unmuted/7", .{}));
}

test "the stop request names the terminal only when muting one" {
    var buf: [160]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try stopRequest(&buf, null), "POST /stop HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.startsWith(u8, try stopRequest(&buf, 12), "POST /stop?session=12 HTTP/1.1\r\n"));
}
