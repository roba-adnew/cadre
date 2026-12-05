//! Claude Code's prompt history, for the composer's up arrow. Claude appends
//! every prompt sent to `~/.claude/history.jsonl`, one JSON object a line:
//! `display` (the prompt as its input showed it, a long paste folded into
//! "[Pasted text #N +M lines]"), `pastedContents` (by N: the text, or a
//! `contentHash` naming `~/.claude/paste-cache/<hash>.txt`), `project` (the
//! folder Claude runs in) and `sessionId`. The format is undocumented: lines
//! that don't parse are skipped, and with no prompts found the up arrow goes
//! to Claude's own input as it used to.

const std = @import("std");

const log = std.log.scoped(.prompt_history);

/// ponytail: only the file's tail is read; a conversation's oldest prompts
/// drop out once other sessions have written this much after them.
const tail_bytes: u64 = 8 << 20;
/// Per list (this conversation's, the rest of the project's).
const max_entries = 200;
const max_paste_bytes = 4 << 20;

const Paste = struct {
    type: []const u8 = "",
    content: ?[]const u8 = null,
    contentHash: ?[]const u8 = null,
};

const Entry = struct {
    display: []const u8 = "",
    pastedContents: std.json.ArrayHashMap(Paste) = .{},
    project: ?[]const u8 = null,
    sessionId: ?[]const u8 = null,
};

/// Prompts newest first: conversation `session_id`'s, then the others sent in
/// `project`. Free with `free`.
pub fn load(allocator: std.mem.Allocator, session_id: ?[]const u8, project: ?[]const u8) ![][]u8 {
    const home = std.posix.getenv("HOME") orelse return error.NoHome;
    var home_dir = try std.fs.openDirAbsolute(home, .{});
    defer home_dir.close();
    var dir = try home_dir.openDir(".claude", .{});
    defer dir.close();
    const file = dir.openFile("history.jsonl", .{}) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer file.close();
    const size = try file.getEndPos();
    const start = size -| tail_bytes;
    const buf = try allocator.alloc(u8, @intCast(size - start));
    defer allocator.free(buf);
    var lines = buf[0..try file.preadAll(buf, start)];
    // Started mid-line: begin at the next whole one.
    if (start > 0) lines = if (std.mem.indexOfScalar(u8, lines, '\n')) |nl| lines[nl + 1 ..] else lines[0..0];
    var pastes: ?std.fs.Dir = dir.openDir("paste-cache", .{}) catch |err| blk: {
        if (err != error.FileNotFound) log.warn("failed to open Claude's paste cache: {}", .{err});
        break :blk null;
    };
    defer if (pastes) |*d| d.close();
    return collect(allocator, lines, session_id, project, pastes);
}

pub fn free(allocator: std.mem.Allocator, entries: [][]u8) void {
    for (entries) |entry| allocator.free(entry);
    allocator.free(entries);
}

/// `lines`: history.jsonl's text, oldest line first.
pub fn collect(allocator: std.mem.Allocator, lines: []const u8, session_id: ?[]const u8, project: ?[]const u8, pastes: ?std.fs.Dir) ![][]u8 {
    var own: std.ArrayList([]u8) = .empty;
    defer {
        for (own.items) |entry| allocator.free(entry);
        own.deinit(allocator);
    }
    var rest: std.ArrayList([]u8) = .empty;
    defer {
        for (rest.items) |entry| allocator.free(entry);
        rest.deinit(allocator);
    }
    var it = std.mem.splitBackwardsScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (own.items.len >= max_entries and rest.items.len >= max_entries) break;
        // Cheap look before parsing: most lines are other projects'.
        const maybe_own = if (session_id) |id| std.mem.indexOf(u8, line, id) != null else false;
        const maybe_rest = if (project) |p| std.mem.indexOf(u8, line, p) != null else false;
        if (!maybe_own and !maybe_rest) continue;
        const parsed = std.json.parseFromSlice(Entry, allocator, line, .{ .ignore_unknown_fields = true }) catch |err| {
            log.debug("skipping a history line: {}", .{err});
            continue;
        };
        defer parsed.deinit();
        const entry = parsed.value;
        const list = if (eqlOpt(entry.sessionId, session_id))
            &own
        else if (eqlOpt(entry.project, project))
            &rest
        else
            continue;
        if (list.items.len >= max_entries) continue;
        const text = try expand(allocator, entry.display, entry.pastedContents, pastes);
        // The same prompt sent twice in a row is recalled once, like a shell's.
        const repeat = list.items.len > 0 and std.mem.eql(u8, list.items[list.items.len - 1], text);
        if (text.len == 0 or repeat or !std.unicode.utf8ValidateSlice(text)) {
            allocator.free(text);
            continue;
        }
        try list.append(allocator, text);
    }
    const out = try allocator.alloc([]u8, own.items.len + rest.items.len);
    @memcpy(out[0..own.items.len], own.items);
    @memcpy(out[own.items.len..], rest.items);
    own.clearRetainingCapacity();
    rest.clearRetainingCapacity();
    return out;
}

fn eqlOpt(a: ?[]const u8, b: ?[]const u8) bool {
    return a != null and b != null and std.mem.eql(u8, a.?, b.?);
}

/// `display` with each "[Pasted text #N ...]" swapped for the text Claude kept
/// for it and each "[Image #N]" dropped (history keeps no images), trimmed.
fn expand(allocator: std.mem.Allocator, display: []const u8, pasted: std.json.ArrayHashMap(Paste), pastes: ?std.fs.Dir) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var rest = display;
    while (std.mem.indexOfScalar(u8, rest, '[')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open, ']') orelse break;
        try out.appendSlice(allocator, rest[0..open]);
        const token = rest[open .. close + 1];
        rest = rest[close + 1 ..];
        if (try pasteText(allocator, token, pasted, pastes)) |text| {
            defer allocator.free(text);
            try out.appendSlice(allocator, text);
        } else if (!std.mem.startsWith(u8, token, "[Image #")) {
            try out.appendSlice(allocator, token);
        }
    }
    try out.appendSlice(allocator, rest);
    return allocator.dupe(u8, std.mem.trim(u8, out.items, " \t\r\n"));
}

fn pasteText(allocator: std.mem.Allocator, token: []const u8, pasted: std.json.ArrayHashMap(Paste), pastes: ?std.fs.Dir) !?[]u8 {
    const prefix = "[Pasted text #";
    if (!std.mem.startsWith(u8, token, prefix)) return null;
    const digits = token[prefix.len..];
    const id = digits[0 .. std.mem.indexOfNone(u8, digits, "0123456789") orelse digits.len];
    const paste = pasted.map.get(id) orelse return null;
    if (paste.content) |content| return try allocator.dupe(u8, content);
    const hash = paste.contentHash orelse return null;
    const dir = pastes orelse return null;
    var name_buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{s}.txt", .{hash}) catch |err| {
        log.debug("paste hash too long: {}", .{err});
        return null;
    };
    return dir.readFileAlloc(allocator, name, max_paste_bytes) catch |err| {
        log.debug("paste {s} unreadable: {}", .{ name, err });
        return null;
    };
}

test "collect: this conversation newest first, then the project's, pastes restored" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "abc.txt", .data = "cached\npaste" });

    const lines =
        \\{"display":"older here","pastedContents":{},"project":"/p","sessionId":"s1"}
        \\{"display":"elsewhere","pastedContents":{},"project":"/q","sessionId":"s3"}
        \\{"display":"other pane","pastedContents":{},"project":"/p","sessionId":"s2"}
        \\{"display":"[Image #2]look [Pasted text #3 +1 lines] and [Pasted text #4]","pastedContents":{"3":{"id":3,"type":"text","content":"inline\ntext"},"4":{"id":4,"type":"text","contentHash":"abc"}},"project":"/p","sessionId":"s1"}
        \\not json s1
        \\{"display":"a[0] stays","pastedContents":{},"project":"/p","sessionId":"s1"}
        \\{"display":"a[0] stays","pastedContents":{},"project":"/p","sessionId":"s1"}
        \\{"display":"[Image #5]","pastedContents":{},"project":"/p","sessionId":"s1"}
    ;
    const got = try collect(allocator, lines, "s1", "/p", tmp.dir);
    defer free(allocator, got);
    const want = [_][]const u8{ "a[0] stays", "look inline\ntext and cached\npaste", "older here", "other pane" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}
