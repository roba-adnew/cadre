//! Which colour each repository's name bars have. Only repos with two or more
//! visible terminals in a window get one.
const std = @import("std");
const c = @import("../c.zig");
const colors = @import("../colors.zig");
const git_dir = @import("../git_dir.zig");

/// Clear of green (done), amber (needs you) and yellow (Cadre in the
/// background), and of the grey of a repo with one terminal.
const dark = [_]c.SDL_Color{
    .{ .r = 178, .g = 132, .b = 255, .a = 255 }, // purple
    .{ .r = 56, .g = 212, .b = 200, .a = 255 }, // teal
    .{ .r = 255, .g = 110, .b = 180, .a = 255 }, // pink
    .{ .r = 100, .g = 160, .b = 255, .a = 255 }, // blue
};
const light = [_]c.SDL_Color{
    .{ .r = 118, .g = 56, .b = 212, .a = 255 },
    .{ .r = 0, .g = 122, .b = 122, .a = 255 },
    .{ .r = 208, .g = 36, .b = 128, .a = 255 },
    .{ .r = 30, .g = 84, .b = 200, .a = 255 },
};

pub const RepoColors = struct {
    slots: [dark.len]Slot = @splat(.{}),

    const Slot = struct { repo: ?u64 = null, last_seen_ms: i64 = 0 };

    /// A repo not drawn for this long can lose its colour to a new one.
    const stale_ms: i64 = 5000;

    /// The bar colour for `sessions[i]`, or null when no other visible
    /// terminal there is in the same repo.
    pub fn colorOf(self: *RepoColors, sessions: anytype, i: usize, theme: *const colors.Theme, now_ms: i64) ?c.SDL_Color {
        if (!sessions[i].isVisible()) return null;
        const repo = keyOf(sessions[i]) orelse return null;
        for (sessions, 0..) |other, j| {
            if (j != i and other.isVisible() and keyOf(other) == repo) break;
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

fn keyOf(session: anytype) ?u64 {
    const place: git_dir.Place = session.place orelse return null;
    return place.key;
}

const TestSession = struct {
    place: ?git_dir.Place,
    visible: bool = true,

    fn isVisible(self: TestSession) bool {
        return self.visible;
    }
};

fn testPlace(key: u64) git_dir.Place {
    return .{ .key = key, .repo = "", .branch = "" };
}

test "only repos shared by visible terminals get a colour" {
    const theme = colors.Theme.default();
    var rc = RepoColors{};
    const sessions = [_]TestSession{
        .{ .place = testPlace(1) },
        .{ .place = testPlace(2) },
        .{ .place = testPlace(1) },
        .{ .place = testPlace(2), .visible = false },
        .{ .place = null },
        .{ .place = null },
        .{ .place = testPlace(3) },
        .{ .place = testPlace(3) },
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
