//! Which colour each repository's thin tile line has in the grid. Only repos
//! with two or more visible terminals in a window get one.
const std = @import("std");
const c = @import("../c.zig");
const colors = @import("../colors.zig");
const Rect = @import("../geom.zig").Rect;

/// Clear of the state borders' blue (focused), green (done) and yellow (needs
/// you, Cadre in the background). No orange: the themes' "needs you" is amber.
const dark = [_]c.SDL_Color{
    .{ .r = 178, .g = 132, .b = 255, .a = 255 }, // purple
    .{ .r = 56, .g = 212, .b = 200, .a = 255 }, // teal
    .{ .r = 255, .g = 110, .b = 180, .a = 255 }, // pink
    .{ .r = 225, .g = 225, .b = 225, .a = 255 }, // white
};
const light = [_]c.SDL_Color{
    .{ .r = 118, .g = 56, .b = 212, .a = 255 },
    .{ .r = 0, .g = 122, .b = 122, .a = 255 },
    .{ .r = 208, .g = 36, .b = 128, .a = 255 },
    .{ .r = 60, .g = 60, .b = 60, .a = 255 },
};

pub const RepoColors = struct {
    slots: [dark.len]Slot = @splat(.{}),

    const Slot = struct { repo: ?u64 = null, last_seen_ms: i64 = 0 };

    /// A repo not drawn for this long can lose its colour to a new one.
    const stale_ms: i64 = 5000;

    /// The line colour for `sessions[i]`, or null when no other visible
    /// terminal there is in the same repo.
    pub fn colorOf(self: *RepoColors, sessions: anytype, i: usize, theme: *const colors.Theme, now_ms: i64) ?c.SDL_Color {
        if (!sessions[i].isVisible()) return null;
        const repo = sessions[i].repo_key orelse return null;
        for (sessions, 0..) |other, j| {
            if (j != i and other.isVisible() and other.repo_key == repo) break;
        } else return null;
        const slot = self.slotFor(repo, now_ms);
        return if (theme.isLight()) light[slot] else dark[slot];
    }

    /// A repo keeps its slot until every slot is taken and another repo needs
    /// one; then the one unseen the longest goes.
    /// ponytail: a fifth repo on screen at once shares a colour; add colours if
    /// grids get that mixed.
    fn slotFor(self: *RepoColors, repo: u64, now_ms: i64) usize {
        for (&self.slots, 0..) |*slot, i| {
            if (slot.repo == repo) {
                slot.last_seen_ms = now_ms;
                return i;
            }
        }
        var pick: usize = 0;
        for (self.slots, 0..) |slot, i| {
            if (slot.repo == null) {
                pick = i;
                break;
            }
            if (slot.last_seen_ms < self.slots[pick].last_seen_ms) pick = i;
        }
        const old = self.slots[pick];
        if (old.repo != null and now_ms - old.last_seen_ms < stale_ms) return @intCast(repo % self.slots.len);
        self.slots[pick] = .{ .repo = repo, .last_seen_ms = now_ms };
        return pick;
    }
};

/// Which of the eight tiles around one are in its repo. Tiles sharing a side
/// are outlined together; one touching at a corner only is not part of the group.
pub const Join = struct {
    up: bool = false,
    down: bool = false,
    left: bool = false,
    right: bool = false,
    up_left: bool = false,
    up_right: bool = false,
    down_left: bool = false,
    down_right: bool = false,

    pub fn any(self: Join) bool {
        return self.up or self.down or self.left or self.right;
    }
};

pub fn joinOf(sessions: anytype, i: usize, cols: usize) Join {
    return .{
        .up = sameRepoAt(sessions, i, cols, -1, 0),
        .down = sameRepoAt(sessions, i, cols, 1, 0),
        .left = sameRepoAt(sessions, i, cols, 0, -1),
        .right = sameRepoAt(sessions, i, cols, 0, 1),
        .up_left = sameRepoAt(sessions, i, cols, -1, -1),
        .up_right = sameRepoAt(sessions, i, cols, -1, 1),
        .down_left = sameRepoAt(sessions, i, cols, 1, -1),
        .down_right = sameRepoAt(sessions, i, cols, 1, 1),
    };
}

fn sameRepoAt(sessions: anytype, i: usize, cols: usize, down: isize, right: isize) bool {
    if (cols == 0 or !sessions[i].isVisible()) return false;
    const repo = sessions[i].repo_key orelse return false;
    const row = @as(isize, @intCast(i / cols)) + down;
    const col = @as(isize, @intCast(i % cols)) + right;
    if (row < 0 or col < 0 or col >= cols) return false;
    const j = @as(usize, @intCast(row)) * cols + @as(usize, @intCast(col));
    return j < sessions.len and sessions[j].isVisible() and sessions[j].repo_key == repo;
}

/// One tile's part of its group's outline, `inset` inside the tile and
/// `thick` wide. A line runs out to the tile's edge on a joined side, where the
/// neighbour's part takes it up, so nothing is drawn outside the tile.
pub fn outline(tile: Rect, inset: c_int, thick: c_int, join: Join, buf: *[12]Rect) []const Rect {
    const near = inset + thick;
    const l: c_int = if (join.left) 0 else inset;
    const t: c_int = if (join.up) 0 else inset;
    const r = tile.w - @as(c_int, if (join.right) 0 else inset);
    const b = tile.h - @as(c_int, if (join.down) 0 else inset);
    const far_x = tile.w - near;
    const far_y = tile.h - near;

    var n: usize = 0;
    const add = struct {
        fn f(out: *[12]Rect, count: *usize, origin: Rect, x: c_int, y: c_int, w: c_int, h: c_int) void {
            out[count.*] = .{ .x = origin.x + x, .y = origin.y + y, .w = w, .h = h };
            count.* += 1;
        }
    }.f;
    if (!join.up) add(buf, &n, tile, l, inset, r - l, thick);
    if (!join.down) add(buf, &n, tile, l, far_y, r - l, thick);
    if (!join.left) add(buf, &n, tile, inset, t, thick, b - t);
    if (!join.right) add(buf, &n, tile, far_x, t, thick, b - t);
    // The group's inner corners: joined on both sides, another repo between them.
    if (join.up and join.left and !join.up_left) {
        add(buf, &n, tile, inset, 0, thick, near);
        add(buf, &n, tile, 0, inset, near, thick);
    }
    if (join.up and join.right and !join.up_right) {
        add(buf, &n, tile, far_x, 0, thick, near);
        add(buf, &n, tile, far_x, inset, near, thick);
    }
    if (join.down and join.left and !join.down_left) {
        add(buf, &n, tile, inset, far_y, thick, near);
        add(buf, &n, tile, 0, far_y, near, thick);
    }
    if (join.down and join.right and !join.down_right) {
        add(buf, &n, tile, far_x, far_y, thick, near);
        add(buf, &n, tile, far_x, far_y, near, thick);
    }
    return buf[0..n];
}

const TestSession = struct {
    repo_key: ?u64,
    visible: bool = true,

    fn isVisible(self: TestSession) bool {
        return self.visible;
    }
};

test "only repos shared by visible terminals get a colour" {
    const theme = colors.Theme.default();
    var rc = RepoColors{};
    const sessions = [_]TestSession{
        .{ .repo_key = 1 },
        .{ .repo_key = 2 },
        .{ .repo_key = 1 },
        .{ .repo_key = 2, .visible = false },
        .{ .repo_key = null },
        .{ .repo_key = null },
        .{ .repo_key = 3 },
        .{ .repo_key = 3 },
    };
    var got: [sessions.len]?c.SDL_Color = undefined;
    for (&got, 0..) |*g, i| g.* = rc.colorOf(&sessions, i, &theme, 0);
    try std.testing.expectEqual(dark[0], got[0].?);
    try std.testing.expectEqual(dark[0], got[2].?);
    try std.testing.expectEqual(dark[1], got[6].?);
    for ([_]usize{ 1, 3, 4, 5 }) |i| try std.testing.expect(got[i] == null);
}

test "a repo keeps its colour until a new repo needs it" {
    var rc = RepoColors{};
    for (0..4) |i| try std.testing.expectEqual(i, rc.slotFor(10 + i, 0));
    // All in use: the fifth shares one and takes nothing.
    try std.testing.expectEqual(@as(usize, 2), rc.slotFor(14, 100));
    for (0..4) |i| {
        if (i != 1) try std.testing.expectEqual(i, rc.slotFor(10 + i, 9000));
    }
    try std.testing.expectEqual(@as(usize, 1), rc.slotFor(14, 9000));
}

/// Draws a grid of 6x6 tiles (a letter per repo) and compares it to a picture.
fn expectOutlines(comptime repos: []const u8, comptime cols: usize, picture: []const []const u8) !void {
    var sessions: [repos.len]TestSession = undefined;
    for (repos, &sessions) |repo, *s| s.* = .{ .repo_key = repo };
    const width = cols * 6;
    var canvas: [repos.len / cols * 6][width]u8 = @splat(@splat('.'));
    for (0..repos.len) |i| {
        const tile = Rect{ .x = @intCast(i % cols * 6), .y = @intCast(i / cols * 6), .w = 6, .h = 6 };
        const join = joinOf(&sessions, i, cols);
        if (!join.any()) continue;
        var buf: [12]Rect = undefined;
        for (outline(tile, 1, 1, join, &buf)) |r| {
            for (0..@intCast(r.h)) |dy| {
                for (0..@intCast(r.w)) |dx| {
                    canvas[@as(usize, @intCast(r.y)) + dy][@as(usize, @intCast(r.x)) + dx] = '#';
                }
            }
        }
    }
    for (picture, &canvas) |want, *got| try std.testing.expectEqualStrings(want, got);
}

test "touching tiles of a repo are outlined as one, inner corner included" {
    // An L, open at each of its four turns.
    try expectOutlines("abaa", 2, &.{
        "............", ".####.......", ".#..#.......", ".#..#.......", ".#..#.......", ".#..#.......",
        ".#..#.......", ".#..#######.", ".#........#.", ".#........#.", ".##########.", "............",
    });
    try expectOutlines("baaa", 2, &.{
        "............", ".......####.", ".......#..#.", ".......#..#.", ".......#..#.", ".......#..#.",
        ".......#..#.", ".#######..#.", ".#........#.", ".#........#.", ".##########.", "............",
    });
    try expectOutlines("aaab", 2, &.{
        "............", ".##########.", ".#........#.", ".#........#.", ".#..#######.", ".#..#.......",
        ".#..#.......", ".#..#.......", ".#..#.......", ".#..#.......", ".####.......", "............",
    });
    try expectOutlines("aaba", 2, &.{
        "............", ".##########.", ".#........#.", ".#........#.", ".#######..#.", ".......#..#.",
        ".......#..#.", ".......#..#.", ".......#..#.", ".......#..#.", ".......####.", "............",
    });
    // A block has nothing at its centre.
    try expectOutlines("aaaa", 2, &.{
        "............", ".##########.", ".#........#.", ".#........#.", ".#........#.", ".#........#.",
        ".#........#.", ".#........#.", ".#........#.", ".#........#.", ".##########.", "............",
    });
}

test "tiles that meet at a corner, or across a row's end, don't join" {
    const diagonal = [_]TestSession{ .{ .repo_key = 1 }, .{ .repo_key = 2 }, .{ .repo_key = 3 }, .{ .repo_key = 1 } };
    try std.testing.expect(!joinOf(&diagonal, 0, 2).any());
    try std.testing.expect(!joinOf(&diagonal, 3, 2).any());
    const wrapped = [_]TestSession{ .{ .repo_key = 2 }, .{ .repo_key = 1 }, .{ .repo_key = 1 }, .{ .repo_key = 3 } };
    try std.testing.expect(!joinOf(&wrapped, 1, 2).any());
    const hidden = [_]TestSession{ .{ .repo_key = 1 }, .{ .repo_key = 1, .visible = false } };
    try std.testing.expect(!joinOf(&hidden, 0, 2).any());
}
