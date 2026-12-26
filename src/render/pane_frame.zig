//! How a pane (a grid tile, or the window in full view) is divided: the name
//! bar on top, the terminal's rows under it. PTY sizing, drawing, mouse hits
//! and the composer all lay a pane out through here, so they can't disagree.
const std = @import("std");
const dpi = @import("../dpi.zig");
const Rect = @import("../geom.zig").Rect;

/// Room between the text and the pane's left and right edges.
pub const side_pt: c_int = 2;
/// The bar takes this much, plus pixels left over that fit no whole row, up to
/// `bar_max_pt`: it never costs a row more than its least height does.
pub const bar_min_pt: c_int = 18;
pub const bar_max_pt: c_int = 22;
/// Room under the last row, before the next pane's bar.
pub const bottom_pt: c_int = 6;

/// What lies above a pane's first row.
pub const Head = struct {
    bar: c_int,
    /// Pixels between the bar and the first row: half of what no row fits in.
    lead: c_int,

    pub fn height(self: Head) c_int {
        return self.bar + self.lead;
    }

    /// Between two heads, for a pane that is changing size.
    pub fn mix(from: Head, to: Head, t: f32) Head {
        return .{ .bar = lerp(from.bar, to.bar, t), .lead = lerp(from.lead, to.lead, t) };
    }
};

fn lerp(a: c_int, b: c_int, t: f32) c_int {
    return a + @as(c_int, @intFromFloat(@round(@as(f32, @floatFromInt(b - a)) * t)));
}

pub fn headOf(pane_h: c_int, cell_h: c_int, ui_scale: f32) Head {
    const ch = @max(1, cell_h);
    const least = dpi.scale(bar_min_pt, ui_scale);
    const under = dpi.scale(bottom_pt, ui_scale);
    const over = @mod(@max(0, pane_h - least - under), ch);
    const bar = @min(dpi.scale(bar_max_pt, ui_scale), least + over);
    return .{ .bar = bar, .lead = @divFloor(@mod(@max(0, pane_h - bar - under), ch), 2) };
}

/// Where the rows go: from the first row's top to the gap at the pane's bottom.
pub fn contentUnder(pane: Rect, head: Head, ui_scale: f32) ?Rect {
    const side = dpi.scale(side_pt, ui_scale);
    const r = Rect{ .x = pane.x + side, .y = pane.y + head.height(), .w = pane.w - side * 2, .h = pane.h - head.height() - dpi.scale(bottom_pt, ui_scale) };
    return if (r.w > 0 and r.h > 0) r else null;
}

pub fn contentOf(pane: Rect, cell_h: c_int, ui_scale: f32) ?Rect {
    return contentUnder(pane, headOf(pane.h, cell_h, ui_scale), ui_scale);
}

test "the bar uses leftover pixels and never costs a row" {
    // The 3x2 grid on a 1920x1022 window: 511 px tiles, 18 px rows.
    try std.testing.expectEqual(Head{ .bar = 19, .lead = 0 }, headOf(511, 18, 1.0));
    try std.testing.expectEqual(@as(c_int, 27), @divFloor(contentOf(.{ .x = 0, .y = 0, .w = 640, .h = 511 }, 18, 1.0).?.h, 18));
    // Three rows of tiles: more left over than the bar takes.
    try std.testing.expectEqual(Head{ .bar = 22, .lead = 3 }, headOf(340, 18, 1.0));
    for ([_]f32{ 1.0, 2.0 }) |ui_scale| {
        const least = dpi.scale(bar_min_pt, ui_scale);
        const under = dpi.scale(bottom_pt, ui_scale);
        for (100..1200) |h| {
            const pane = Rect{ .x = 5, .y = 7, .w = 640, .h = @intCast(h) };
            const content = contentOf(pane, 18, ui_scale) orelse return error.TestUnexpectedNull;
            try std.testing.expectEqual(@divFloor(pane.h - least - under, 18), @divFloor(content.h, 18));
            try std.testing.expectEqual(pane.y + pane.h - under, content.y + content.h);
        }
    }
    try std.testing.expectEqual(@as(?Rect, null), contentOf(.{ .x = 0, .y = 0, .w = 640, .h = 10 }, 18, 1.0));
}

test "a pane changing size goes from one head to the other" {
    const a = Head{ .bar = 16, .lead = 0 };
    const b = Head{ .bar = 22, .lead = 8 };
    try std.testing.expectEqual(a, Head.mix(a, b, 0));
    try std.testing.expectEqual(b, Head.mix(a, b, 1));
    try std.testing.expectEqual(Head{ .bar = 19, .lead = 4 }, Head.mix(a, b, 0.5));
}
