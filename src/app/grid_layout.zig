// Dynamic grid layout management for the terminal wall.
// Handles automatic grid expansion/contraction as terminals are added/removed.
const std = @import("std");
const geom = @import("../geom.zig");
const easing = @import("../anim/easing.zig");

const Rect = geom.Rect;
const log = std.log.scoped(.grid_layout);

pub const max_grid_size: usize = 12;
pub const max_terminals: usize = max_grid_size * max_grid_size;
/// Grid shapes a window keeps lines for (there are 24 `calculateDimensions` can pick).
pub const max_kept_shapes: usize = 32;

/// Represents a position in the grid (column, row).
pub const GridPosition = struct {
    col: usize,
    row: usize,

    pub fn toIndex(self: GridPosition, cols: usize) usize {
        return self.row * cols + self.col;
    }

    pub fn fromIndex(idx: usize, cols: usize) GridPosition {
        return .{
            .col = idx % cols,
            .row = idx / cols,
        };
    }
};

/// Where a grid shape's inner lines sit, as fractions of the grid's width and
/// height: `col[k]` is the line right of column k, `row[k]` the line under row
/// k. Only the first cols-1 / rows-1 entries mean anything.
pub const Splits = struct {
    col: [max_grid_size - 1]f64 = @splat(0),
    row: [max_grid_size - 1]f64 = @splat(0),

    pub fn equal(cols: usize, rows: usize) Splits {
        var self = Splits{};
        equalize(self.col[0 .. cols - 1]);
        equalize(self.row[0 .. rows - 1]);
        return self;
    }

    fn equalize(fracs: []f64) void {
        const n: f64 = @floatFromInt(fracs.len + 1);
        for (fracs, 1..) |*f, k| f.* = @as(f64, @floatFromInt(k)) / n;
    }
};

pub const Axis = enum { col, row };

/// A window's grid lines in render pixels: column c spans `xs[c]..xs[c+1]`,
/// row r spans `ys[r]..ys[r+1]`. The far lines sit at a whole multiple of the
/// even tile size (`render / cols`, as tiles always were), so even splits give
/// exactly the tiles the grid had before its lines could move.
pub const GridLines = struct {
    cols: usize = 1,
    rows: usize = 1,
    xs: [max_grid_size + 1]c_int = @splat(0),
    ys: [max_grid_size + 1]c_int = @splat(0),

    pub fn init(cols: usize, rows: usize, width: c_int, height: c_int, splits: *const Splits) GridLines {
        var self = GridLines{ .cols = cols, .rows = rows };
        place(self.xs[0 .. cols + 1], width, splits.col[0 .. cols - 1]);
        place(self.ys[0 .. rows + 1], height, splits.row[0 .. rows - 1]);
        return self;
    }

    pub fn equal(cols: usize, rows: usize, width: c_int, height: c_int) GridLines {
        return init(cols, rows, width, height, &Splits.equal(cols, rows));
    }

    fn place(out: []c_int, extent: c_int, fracs: []const f64) void {
        const n: c_int = @intCast(out.len - 1);
        const end = @max(0, @divFloor(extent, n)) * n;
        out[0] = 0;
        out[out.len - 1] = end;
        for (fracs, 1..) |f, k| out[k] = @intFromFloat(@round(f * @as(f64, @floatFromInt(end))));
    }

    pub fn tileRect(self: *const GridLines, idx: usize) Rect {
        const col = idx % self.cols;
        const row = idx / self.cols;
        const x = self.xs[col];
        const w = self.xs[col + 1] - x;
        if (row < self.rows) return .{ .x = x, .y = self.ys[row], .w = w, .h = self.ys[row + 1] - self.ys[row] };
        // Past the last row (a terminal parked off the grid): even rows go on below it.
        const h = @divFloor(self.ys[self.rows], @as(c_int, @intCast(self.rows)));
        return .{ .x = x, .y = @as(c_int, @intCast(row)) * h, .w = w, .h = h };
    }

    /// The column under `x`; left of the grid is column 0, and right of its
    /// last line is the last column.
    pub fn colAt(self: *const GridLines, x: c_int) usize {
        return lastAtOrBefore(self.xs[1..self.cols], x);
    }

    pub fn rowAt(self: *const GridLines, y: c_int) usize {
        return lastAtOrBefore(self.ys[1..self.rows], y);
    }

    pub fn tileAt(self: *const GridLines, x: c_int, y: c_int) usize {
        return self.rowAt(y) * self.cols + self.colAt(x);
    }

    /// How many of the `inner` lines (in order) sit at or before `v`.
    fn lastAtOrBefore(inner: []const c_int, v: c_int) usize {
        var n: usize = 0;
        while (n < inner.len and inner[n] <= v) n += 1;
        return n;
    }

    /// The pixel position of every line along `axis`, outer ones included.
    pub fn edges(self: *const GridLines, axis: Axis) []const c_int {
        return switch (axis) {
            .col => self.xs[0 .. self.cols + 1],
            .row => self.ys[0 .. self.rows + 1],
        };
    }
};

/// A grid shape and where its lines were last.
pub const ShapeSplits = struct {
    cols: usize = 1,
    rows: usize = 1,
    splits: Splits = .{},

    /// "3x2:0.40000,0.70000:0.50000" (column lines, then row lines), as
    /// persistence.toml keeps it.
    pub fn format(self: ShapeSplits, buf: []u8) ![]const u8 {
        var w = std.Io.Writer.fixed(buf);
        try w.print("{d}x{d}:", .{ self.cols, self.rows });
        for (self.splits.col[0 .. self.cols - 1], 0..) |f, i| try w.print("{s}{d:.5}", .{ if (i == 0) "" else ",", f });
        try w.writeAll(":");
        for (self.splits.row[0 .. self.rows - 1], 0..) |f, i| try w.print("{s}{d:.5}", .{ if (i == 0) "" else ",", f });
        return w.buffered();
    }

    /// Null for anything `format` didn't write, or lines out of order.
    pub fn parse(text: []const u8) ?ShapeSplits {
        var parts = std.mem.splitScalar(u8, text, ':');
        const dims = parts.next() orelse return null;
        const x = std.mem.indexOfScalar(u8, dims, 'x') orelse return null;
        const cols = std.fmt.parseInt(usize, dims[0..x], 10) catch return null;
        const rows = std.fmt.parseInt(usize, dims[x + 1 ..], 10) catch return null;
        if (cols == 0 or rows == 0 or cols > max_grid_size or rows > max_grid_size) return null;
        var self = ShapeSplits{ .cols = cols, .rows = rows };
        if (!parseFracs(parts.next() orelse return null, self.splits.col[0 .. cols - 1])) return null;
        if (!parseFracs(parts.next() orelse return null, self.splits.row[0 .. rows - 1])) return null;
        if (parts.next() != null) return null;
        return self;
    }

    fn parseFracs(text: []const u8, out: []f64) bool {
        if (out.len == 0) return text.len == 0;
        var it = std.mem.splitScalar(u8, text, ',');
        var prev: f64 = 0;
        for (out) |*f| {
            f.* = std.fmt.parseFloat(f64, it.next() orelse return false) catch return false;
            if (!(f.* > prev and f.* < 1)) return false;
            prev = f.*;
        }
        return it.next() == null;
    }
};

/// Animation state for a terminal moving between grid positions.
pub const TerminalAnimation = struct {
    session_idx: usize,
    start_rect: Rect,
    target_rect: Rect,
    start_time: i64,
};

/// Describes how a session moves when the grid layout changes.
pub const SessionMove = struct {
    session_idx: usize,
    old_index: ?usize,
};

/// Manages dynamic grid dimensions based on active terminal count.
pub const GridLayout = struct {
    cols: usize,
    rows: usize,
    /// Animations for terminals moving during grid resize.
    animations: std.ArrayList(TerminalAnimation),
    /// Timestamp when grid resize animation started.
    resize_start_time: i64,
    /// Previous dimensions before resize (for animation).
    prev_cols: usize,
    prev_rows: usize,
    /// Whether a grid resize animation is in progress.
    is_resizing: bool,
    /// Duration of the in-flight animation. Reflow (add/remove) uses the
    /// default; drag-reorder slides use the snappier reorder_duration_ms.
    duration_ms: i64 = animation_duration_ms,
    allocator: std.mem.Allocator,
    /// The current shape's lines (see `setShape`).
    current: ShapeSplits = .{},
    /// Each shape this window has shown, with its lines as they were last.
    shapes: [max_kept_shapes]ShapeSplits = undefined,
    shape_count: usize = 0,
    /// Bumped whenever the kept lines change (persistence watches it).
    kept_version: u64 = 0,

    pub const animation_duration_ms: i64 = 300;
    /// Drag-reorder re-slots are one-cell hops committed live mid-drag; the
    /// reflow duration reads as lag there, so they slide faster.
    pub const reorder_duration_ms: i64 = 140;

    pub fn init(allocator: std.mem.Allocator) !GridLayout {
        return .{
            .cols = 1,
            .rows = 1,
            .animations = try std.ArrayList(TerminalAnimation).initCapacity(allocator, 16),
            .resize_start_time = 0,
            .prev_cols = 1,
            .prev_rows = 1,
            .is_resizing = false,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GridLayout) void {
        self.animations.deinit(self.allocator);
    }

    /// Calculate optimal grid dimensions for a given terminal count.
    /// Maintains cols >= rows invariant.
    pub fn calculateDimensions(count: usize) struct { cols: usize, rows: usize } {
        if (count == 0) return .{ .cols = 1, .rows = 1 };
        if (count == 1) return .{ .cols = 1, .rows = 1 };
        if (count == 2) return .{ .cols = 2, .rows = 1 };
        // 3 terminals lay out as a single horizontal row (3x1) rather than a
        // 2x2 grid with an empty cell. The general search below caps cols at
        // rows+1, so it would pick 2x2 for count=3 — hence this explicit case.
        if (count == 3) return .{ .cols = 3, .rows = 1 };

        // Find smallest grid where cols >= rows and cols * rows >= count
        var rows: usize = 1;
        while (rows <= max_grid_size) : (rows += 1) {
            // Start with square, then try cols = rows + 1
            var cols = rows;
            while (cols <= max_grid_size and cols <= rows + 1) : (cols += 1) {
                if (cols * rows >= count) {
                    return .{ .cols = cols, .rows = rows };
                }
            }
        }

        return .{ .cols = max_grid_size, .rows = max_grid_size };
    }

    /// Returns the total capacity of the current grid.
    pub fn capacity(self: *const GridLayout) usize {
        return self.cols * self.rows;
    }

    /// Check if the grid needs to expand to fit one more terminal.
    pub fn needsExpansion(self: *const GridLayout, active_count: usize) bool {
        return active_count >= self.capacity();
    }

    /// Convert session index to grid position.
    pub fn indexToPosition(self: *const GridLayout, idx: usize) GridPosition {
        return GridPosition.fromIndex(idx, self.cols);
    }

    /// Start a grid resize animation with the default reflow duration.
    pub fn startResize(
        self: *GridLayout,
        new_cols: usize,
        new_rows: usize,
        now: i64,
        render_width: c_int,
        render_height: c_int,
        session_moves: []const SessionMove,
    ) !void {
        return self.startResizeWithDuration(new_cols, new_rows, now, render_width, render_height, session_moves, animation_duration_ms);
    }

    pub fn startResizeWithDuration(
        self: *GridLayout,
        new_cols: usize,
        new_rows: usize,
        now: i64,
        render_width: c_int,
        render_height: c_int,
        session_moves: []const SessionMove,
        duration_ms: i64,
    ) !void {
        log.debug("start resize {d}x{d} -> {d}x{d} moves={d}", .{
            self.cols,
            self.rows,
            new_cols,
            new_rows,
            session_moves.len,
        });

        // Seed each move's start from its mid-flight rect when a prior
        // resize/reorder is still animating, so rapid changes retarget from
        // where the tile is DRAWN instead of snapping to its layout cell
        // first. Must read before the old animation list is cleared; keyed by
        // old_index, which is the tile's array index while that animation ran.
        var seeded: [max_terminals]?Rect = undefined;
        for (session_moves, 0..) |move, i| {
            if (i >= max_terminals) break;
            seeded[i] = if (move.old_index) |old_idx| self.getAnimatedRect(old_idx, now) else null;
        }

        self.animations.clearRetainingCapacity();
        self.prev_cols = self.cols;
        self.prev_rows = self.rows;
        self.resize_start_time = now;
        self.duration_ms = duration_ms;

        // Calculate where each active session will move from/to
        const old_lines = self.lines(render_width, render_height);
        self.setShape(new_cols, new_rows);
        const new_lines = self.lines(render_width, render_height);

        for (session_moves, 0..) |move, i| {
            const target_rect = new_lines.tileRect(move.session_idx);
            const seeded_rect: ?Rect = if (i < max_terminals) seeded[i] else null;
            const start_rect = seeded_rect orelse if (move.old_index) |old_idx| old_lines.tileRect(old_idx) else target_rect;

            try self.animations.append(self.allocator, .{
                .session_idx = move.session_idx,
                .start_rect = start_rect,
                .target_rect = target_rect,
                .start_time = now,
            });
        }

        self.is_resizing = true;
    }

    /// Switch to a `cols` x `rows` grid. Its lines come back as they were the
    /// last time it showed; a shape showing for the first time keeps the column
    /// lines of the shape before it when the column count is the same (rows
    /// likewise), and splits evenly otherwise.
    pub fn setShape(self: *GridLayout, cols: usize, rows: usize) void {
        self.cols = cols;
        self.rows = rows;
        if (self.current.cols == cols and self.current.rows == rows) return;
        const prev = self.current;
        self.current = for (self.shapes[0..self.shape_count]) |s| {
            if (s.cols == cols and s.rows == rows) break s;
        } else blk: {
            var next = ShapeSplits{ .cols = cols, .rows = rows, .splits = Splits.equal(cols, rows) };
            if (prev.cols == cols) next.splits.col = prev.splits.col;
            if (prev.rows == rows) next.splits.row = prev.splits.row;
            self.remember(next);
            break :blk next;
        };
    }

    /// The grid's lines in a `width` x `height` render area.
    pub fn lines(self: *const GridLayout, width: c_int, height: c_int) GridLines {
        // Shape set without setShape (cols/rows assigned directly): even lines.
        if (self.current.cols != self.cols or self.current.rows != self.rows) return GridLines.equal(self.cols, self.rows, width, height);
        return GridLines.init(self.cols, self.rows, width, height, &self.current.splits);
    }

    /// Move inner line `line` along `axis` (1 = the line right of the first
    /// column, or under the first row) to pixel `px`, keeping every tile at
    /// least `min_px`. Returns whether the line moved.
    pub fn moveLine(self: *GridLayout, axis: Axis, line: usize, px: c_int, width: c_int, height: c_int, min_px: c_int) bool {
        self.setShape(self.cols, self.rows);
        const grid_lines = self.lines(width, height);
        const at = grid_lines.edges(axis);
        if (line == 0 or line + 1 >= at.len) return false;
        const lo = at[line - 1] + min_px;
        const hi = at[line + 1] - min_px;
        if (lo > hi) return false;
        const to = std.math.clamp(px, lo, hi);
        if (to == at[line]) return false;
        const fracs = switch (axis) {
            .col => &self.current.splits.col,
            .row => &self.current.splits.row,
        };
        fracs[line - 1] = @as(f64, @floatFromInt(to)) / @as(f64, @floatFromInt(at[at.len - 1]));
        self.remember(self.current);
        return true;
    }

    /// Even lines for the current shape (double-click on a line).
    pub fn resetLines(self: *GridLayout) void {
        self.setShape(self.cols, self.rows);
        self.current.splits = Splits.equal(self.cols, self.rows);
        self.remember(self.current);
    }

    /// Keep `entry` as its shape's lines, replacing what was kept for that
    /// shape. Full, the shape kept longest ago makes room.
    pub fn remember(self: *GridLayout, entry: ShapeSplits) void {
        self.kept_version += 1;
        for (self.shapes[0..self.shape_count]) |*s| {
            if (s.cols == entry.cols and s.rows == entry.rows) {
                s.* = entry;
                return;
            }
        }
        if (self.shape_count == self.shapes.len) {
            std.mem.copyForwards(ShapeSplits, self.shapes[0 .. self.shapes.len - 1], self.shapes[1..]);
            self.shape_count -= 1;
        }
        self.shapes[self.shape_count] = entry;
        self.shape_count += 1;
    }

    /// Bring back lines an earlier run kept (`ShapeSplits.format` texts). The
    /// current shape takes its kept lines at once.
    pub fn restoreShapes(self: *GridLayout, texts: []const []const u8) void {
        for (texts) |text| {
            const entry = ShapeSplits.parse(text) orelse {
                log.warn("ignoring unreadable grid lines \"{s}\"", .{text});
                continue;
            };
            self.remember(entry);
            if (entry.cols == self.cols and entry.rows == self.rows) self.current = entry;
        }
    }

    /// Every shape whose lines are kept, for persistence.
    pub fn keptShapes(self: *const GridLayout) []const ShapeSplits {
        return self.shapes[0..self.shape_count];
    }

    /// Update resize animation state. Returns true if animation is complete.
    pub fn updateResize(self: *GridLayout, now: i64) bool {
        if (!self.is_resizing) return true;

        const elapsed = now - self.resize_start_time;
        if (elapsed >= self.duration_ms) {
            self.is_resizing = false;
            self.animations.clearRetainingCapacity();
            return true;
        }
        return false;
    }

    pub fn cancelResize(self: *GridLayout) void {
        log.debug("cancel resize {d}x{d} anims={d}", .{ self.cols, self.rows, self.animations.items.len });
        self.is_resizing = false;
        self.resize_start_time = 0;
        self.animations.clearRetainingCapacity();
    }

    /// Get the current animated rect for a session during resize.
    pub fn getAnimatedRect(
        self: *const GridLayout,
        session_idx: usize,
        now: i64,
    ) ?Rect {
        if (!self.is_resizing) return null;

        for (self.animations.items) |anim| {
            if (anim.session_idx == session_idx) {
                const elapsed = now - anim.start_time;
                const progress = @min(1.0, @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(self.duration_ms)));
                // Gentle sine ease: large grid reflows move hundreds of px, and
                // cubic's 3x peak velocity made the middle frames teleport. Sine's
                // ~1.57x peak keeps per-frame motion small enough to read as a glide.
                const eased = easing.easeInOutSine(progress);
                return interpolateRect(anim.start_rect, anim.target_rect, eased);
            }
        }

        // Session wasn't in the animation list - it's a new cell
        return null;
    }

    fn interpolateRect(start: Rect, target: Rect, progress: f32) Rect {
        return Rect{
            .x = start.x + @as(c_int, @intFromFloat(@as(f32, @floatFromInt(target.x - start.x)) * progress)),
            .y = start.y + @as(c_int, @intFromFloat(@as(f32, @floatFromInt(target.y - start.y)) * progress)),
            .w = start.w + @as(c_int, @intFromFloat(@as(f32, @floatFromInt(target.w - start.w)) * progress)),
            .h = start.h + @as(c_int, @intFromFloat(@as(f32, @floatFromInt(target.h - start.h)) * progress)),
        };
    }
};

test "calculateDimensions" {
    // 0-1 terminals: 1x1
    try std.testing.expectEqual(@as(usize, 1), GridLayout.calculateDimensions(0).cols);
    try std.testing.expectEqual(@as(usize, 1), GridLayout.calculateDimensions(0).rows);
    try std.testing.expectEqual(@as(usize, 1), GridLayout.calculateDimensions(1).cols);
    try std.testing.expectEqual(@as(usize, 1), GridLayout.calculateDimensions(1).rows);

    // 2 terminals: 2x1
    try std.testing.expectEqual(@as(usize, 2), GridLayout.calculateDimensions(2).cols);
    try std.testing.expectEqual(@as(usize, 1), GridLayout.calculateDimensions(2).rows);

    // 3 terminals: 3x1 (single horizontal row)
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(3).cols);
    try std.testing.expectEqual(@as(usize, 1), GridLayout.calculateDimensions(3).rows);
    // 4 terminals: 2x2
    try std.testing.expectEqual(@as(usize, 2), GridLayout.calculateDimensions(4).cols);
    try std.testing.expectEqual(@as(usize, 2), GridLayout.calculateDimensions(4).rows);

    // 5-6 terminals: 3x2
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(5).cols);
    try std.testing.expectEqual(@as(usize, 2), GridLayout.calculateDimensions(5).rows);
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(6).cols);
    try std.testing.expectEqual(@as(usize, 2), GridLayout.calculateDimensions(6).rows);

    // 7-9 terminals: 3x3
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(7).cols);
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(7).rows);
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(9).cols);
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(9).rows);

    // 10-12 terminals: 4x3
    try std.testing.expectEqual(@as(usize, 4), GridLayout.calculateDimensions(10).cols);
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(10).rows);
    try std.testing.expectEqual(@as(usize, 4), GridLayout.calculateDimensions(12).cols);
    try std.testing.expectEqual(@as(usize, 3), GridLayout.calculateDimensions(12).rows);
}

test "startResizeWithDuration retargets from the mid-flight rect" {
    var grid = try GridLayout.init(std.testing.allocator);
    defer grid.deinit();
    grid.cols = 2;
    grid.rows = 2;

    // Slide the tile from cell 0 to cell 1 (200x200 window, 100px cells).
    const moves1 = [_]SessionMove{.{ .session_idx = 1, .old_index = 0 }};
    try grid.startResizeWithDuration(2, 2, 0, 200, 200, &moves1, 140);
    const mid = grid.getAnimatedRect(1, 70) orelse return error.MissingAnimation;
    try std.testing.expect(mid.x > 0 and mid.x < 100); // strictly between cells

    // Send it back while the first slide is in flight: the new animation must
    // start from the DRAWN mid-flight rect, not snap to cell 1 first.
    const moves2 = [_]SessionMove{.{ .session_idx = 0, .old_index = 1 }};
    try grid.startResizeWithDuration(2, 2, 70, 200, 200, &moves2, 140);
    try std.testing.expectEqual(mid, grid.animations.items[0].start_rect);
    try std.testing.expectEqual(@as(c_int, 0), grid.animations.items[0].target_rect.x);
}

test "updateResize completes at the configured duration" {
    var grid = try GridLayout.init(std.testing.allocator);
    defer grid.deinit();
    grid.cols = 2;
    grid.rows = 1;
    const moves = [_]SessionMove{.{ .session_idx = 0, .old_index = 1 }};

    try grid.startResizeWithDuration(2, 1, 0, 200, 100, &moves, GridLayout.reorder_duration_ms);
    try std.testing.expect(!grid.updateResize(GridLayout.reorder_duration_ms - 1));
    try std.testing.expect(grid.updateResize(GridLayout.reorder_duration_ms));

    // The plain startResize path keeps the default reflow duration.
    try grid.startResize(2, 1, 0, 200, 100, &moves);
    try std.testing.expect(!grid.updateResize(GridLayout.animation_duration_ms - 1));
    try std.testing.expect(grid.updateResize(GridLayout.animation_duration_ms));
}

test "even GridLines give exactly the tiles of the old render / cols formula" {
    const sizes = [_]c_int{ 0, 1, 7, 799, 800, 1279, 1280, 1281, 2559, 3024, 5119, 6016 };
    for (1..max_grid_size + 1) |cols| {
        for (1..max_grid_size + 1) |rows| {
            for (sizes) |w| {
                for (sizes) |h| {
                    const lines = GridLines.equal(cols, rows, w, h);
                    const cw = @divFloor(w, @as(c_int, @intCast(cols)));
                    const ch = @divFloor(h, @as(c_int, @intCast(rows)));
                    // Every slot of the grid plus a row of parked ones under it.
                    for (0..cols * (rows + 1)) |i| {
                        const old = Rect{
                            .x = @as(c_int, @intCast(i % cols)) * cw,
                            .y = @as(c_int, @intCast(i / cols)) * ch,
                            .w = cw,
                            .h = ch,
                        };
                        try std.testing.expectEqual(old, lines.tileRect(i));
                    }
                    // Hit test: min(floor(p / cell), n - 1), as layout.calculateHoveredSession did.
                    if (cw > 0 and ch > 0) {
                        var x: c_int = 0;
                        while (x < w) : (x += @max(1, @divFloor(w, 37))) {
                            const want: usize = @min(@as(usize, @intCast(@divFloor(x, cw))), cols - 1);
                            try std.testing.expectEqual(want, lines.colAt(x));
                        }
                        var y: c_int = 0;
                        while (y < h) : (y += @max(1, @divFloor(h, 29))) {
                            const want: usize = @min(@as(usize, @intCast(@divFloor(y, ch))), rows - 1);
                            try std.testing.expectEqual(want, lines.rowAt(y));
                        }
                    }
                }
            }
        }
    }
}

test "setShape keeps each shape's lines and seeds a new shape from the one before" {
    var grid = try GridLayout.init(std.testing.allocator);
    defer grid.deinit();
    grid.setShape(3, 2);
    try std.testing.expect(grid.moveLine(.col, 1, 300, 1200, 800, 50));
    try std.testing.expect(grid.moveLine(.row, 1, 500, 1200, 800, 50));
    try std.testing.expectEqual(@as(c_int, 300), grid.lines(1200, 800).xs[1]);

    // 3x3 is new: same column count, so it takes 3x2's column lines; rows even.
    grid.setShape(3, 3);
    const l33 = grid.lines(1200, 900);
    try std.testing.expectEqual(@as(c_int, 300), l33.xs[1]);
    try std.testing.expectEqual(@as(c_int, 300), l33.ys[1]);
    try std.testing.expect(grid.moveLine(.col, 1, 600, 1200, 900, 50));

    // 4x3 is new with a different column count: even columns, 3x3's rows.
    grid.setShape(4, 3);
    try std.testing.expectEqual(@as(c_int, 300), grid.lines(1200, 900).xs[1]);

    // Back to 3x2: its own lines, untouched by the 3x3 drag.
    grid.setShape(3, 2);
    const l32 = grid.lines(1200, 800);
    try std.testing.expectEqual(@as(c_int, 300), l32.xs[1]);
    try std.testing.expectEqual(@as(c_int, 500), l32.ys[1]);
    grid.setShape(3, 3);
    try std.testing.expectEqual(@as(c_int, 600), grid.lines(1200, 900).xs[1]);

    // Reset: this shape only.
    grid.resetLines();
    try std.testing.expectEqual(@as(c_int, 400), grid.lines(1200, 900).xs[1]);
    grid.setShape(3, 2);
    try std.testing.expectEqual(@as(c_int, 300), grid.lines(1200, 800).xs[1]);
}

test "restoreShapes brings back kept lines, the current shape's at once" {
    var grid = try GridLayout.init(std.testing.allocator);
    defer grid.deinit();
    grid.setShape(3, 2);
    grid.restoreShapes(&.{ "3x2:0.25000,0.50000:0.75000", "nonsense", "2x2:0.50000:0.25000" });
    const l32 = grid.lines(1200, 800);
    try std.testing.expectEqual(@as(c_int, 300), l32.xs[1]);
    try std.testing.expectEqual(@as(c_int, 600), l32.ys[1]);
    grid.setShape(2, 2);
    try std.testing.expectEqual(@as(c_int, 200), grid.lines(1200, 800).ys[1]);
}

test "moveLine keeps every tile at least the minimum" {
    var grid = try GridLayout.init(std.testing.allocator);
    defer grid.deinit();
    grid.setShape(3, 1);
    // Lines at 400 and 800; the first can go no further than 800 - 100.
    try std.testing.expect(grid.moveLine(.col, 1, 790, 1200, 600, 100));
    try std.testing.expectEqual(@as(c_int, 700), grid.lines(1200, 600).xs[1]);
    try std.testing.expect(grid.moveLine(.col, 1, -50, 1200, 600, 100));
    try std.testing.expectEqual(@as(c_int, 100), grid.lines(1200, 600).xs[1]);
    // Already there; outer lines and lines a 1-row grid hasn't don't move.
    try std.testing.expect(!grid.moveLine(.col, 1, 100, 1200, 600, 100));
    try std.testing.expect(!grid.moveLine(.col, 0, 10, 1200, 600, 100));
    try std.testing.expect(!grid.moveLine(.col, 3, 10, 1200, 600, 100));
    try std.testing.expect(!grid.moveLine(.row, 1, 10, 1200, 600, 100));
    // Lines keep their place as fractions when the window changes size.
    try std.testing.expectEqual(@as(c_int, 200), grid.lines(2400, 600).xs[1]);
}

test "ShapeSplits round-trips through its persistence text" {
    var grid = try GridLayout.init(std.testing.allocator);
    defer grid.deinit();
    grid.setShape(3, 2);
    _ = grid.moveLine(.col, 2, 1000, 1200, 800, 50);
    var buf: [256]u8 = undefined;
    const text = try grid.current.format(&buf);
    try std.testing.expectEqualStrings("3x2:0.33333,0.83333:0.50000", text);
    const back = ShapeSplits.parse(text) orelse return error.ParseFailed;
    try std.testing.expectEqual(GridLines.init(3, 2, 1200, 800, &grid.current.splits), GridLines.init(3, 2, 1200, 800, &back.splits));
    try std.testing.expect(ShapeSplits.parse("1x1::") != null);
    try std.testing.expect(ShapeSplits.parse("3x2:0.5,0.4:0.5") == null); // out of order
    try std.testing.expect(ShapeSplits.parse("3x2:0.3:0.5") == null); // a line short
    try std.testing.expect(ShapeSplits.parse("13x1::") == null);
    try std.testing.expect(ShapeSplits.parse("garbage") == null);
}

test "GridPosition" {
    const pos = GridPosition{ .col = 2, .row = 1 };
    try std.testing.expectEqual(@as(usize, 5), pos.toIndex(3));

    const pos2 = GridPosition.fromIndex(5, 3);
    try std.testing.expectEqual(@as(usize, 2), pos2.col);
    try std.testing.expectEqual(@as(usize, 1), pos2.row);
}
