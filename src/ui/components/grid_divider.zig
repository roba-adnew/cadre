//! The lines between grid tiles: drag one to resize the tiles on both sides
//! of it (a column line runs the grid's full height, a row line its full
//! width), double-click one to split that grid shape evenly again. Inside a
//! line's thin band this wins over everything the tiles do with the mouse.
const std = @import("std");
const c = @import("../../c.zig");
const dpi = @import("../../dpi.zig");
const types = @import("../types.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;
const UiComponent = @import("../component.zig").UiComponent;

const log = std.log.scoped(.grid_divider);

/// Points either side of a line that still grab it.
const band_pt: c_int = 4;
/// Width of the line drawn while it is hovered or dragged.
const highlight_pt: c_int = 2;

pub const Grab = struct {
    axis: types.Axis,
    line: usize,
    /// The grid shape the line belongs to: a grab outlives no shape change.
    cols: usize,
    rows: usize,

    fn fits(self: Grab, lines: *const types.GridLines) bool {
        return self.cols == lines.cols and self.rows == lines.rows;
    }
};

/// The inner line whose band holds (x, y); where a column and a row line
/// cross, the nearer one.
pub fn lineAt(lines: *const types.GridLines, x: c_int, y: c_int, band: c_int) ?Grab {
    const xs = lines.edges(.col);
    const ys = lines.edges(.row);
    if (x < 0 or y < 0 or x >= xs[xs.len - 1] or y >= ys[ys.len - 1]) return null;
    const col = nearest(xs, x, band);
    const row = nearest(ys, y, band);
    const near = blk: {
        if (col) |cl| {
            if (row) |rw| if (rw.dist < cl.dist) break :blk .{ types.Axis.row, rw.line };
            break :blk .{ types.Axis.col, cl.line };
        }
        if (row) |rw| break :blk .{ types.Axis.row, rw.line };
        return null;
    };
    return .{ .axis = near[0], .line = near[1], .cols = lines.cols, .rows = lines.rows };
}

fn sameGrab(a: ?Grab, b: ?Grab) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.meta.eql(a.?, b.?);
}

const Near = struct { line: usize, dist: c_int };

fn nearest(edges: []const c_int, v: c_int, band: c_int) ?Near {
    var best: ?Near = null;
    for (edges[1 .. edges.len - 1], 1..) |e, line| {
        const dist: c_int = @intCast(@abs(v - e));
        if (dist > band) continue;
        if (best == null or dist < best.?.dist) best = .{ .line = line, .dist = dist };
    }
    return best;
}

pub const GridDividerComponent = struct {
    allocator: std.mem.Allocator,
    resize_ew: ?*c.SDL_Cursor = null,
    resize_ns: ?*c.SDL_Cursor = null,
    hover: ?Grab = null,
    drag: ?Drag = null,
    /// The line the last press was on (null: off the lines), so only a
    /// double-click that is all on one line resets.
    last_press: ?Grab = null,
    guard: FirstFrameGuard = .{},

    const Drag = struct {
        grab: Grab,
        /// Pointer minus line where the press was, so the line doesn't jump to it.
        offset: c_int,
        /// Where the line was last asked to go.
        px: c_int,
    };

    pub fn init(allocator: std.mem.Allocator) !*GridDividerComponent {
        const self = try allocator.create(GridDividerComponent);
        self.* = .{
            .allocator = allocator,
            .resize_ew = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_EW_RESIZE),
            .resize_ns = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_NS_RESIZE),
        };
        return self;
    }

    pub fn asComponent(self: *GridDividerComponent) UiComponent {
        // Above the tiles' own mouse handling (session interaction, -100),
        // under every overlay.
        return .{ .ptr = self, .vtable = &vtable, .z_index = 50 };
    }

    fn grabAt(host: *const types.UiHost, x: c_int, y: c_int) ?Grab {
        if (host.view_mode != .Grid) return null;
        return lineAt(&host.lines, x, y, dpi.scale(band_pt, host.ui_scale));
    }

    fn setHover(self: *GridDividerComponent, grab: ?Grab) void {
        if (sameGrab(grab, self.hover)) return;
        self.hover = grab;
        self.guard.markTransition();
        const cursor = if (grab) |g| switch (g.axis) {
            .col => self.resize_ew,
            .row => self.resize_ns,
        } else c.SDL_GetDefaultCursor();
        if (cursor) |cur| _ = c.SDL_SetCursor(cur);
    }

    fn emit(actions: *types.UiActionQueue, drag: Drag, done: bool) void {
        actions.append(.{ .MoveGridLine = .{ .axis = drag.grab.axis, .line = drag.grab.line, .px = drag.px, .done = done } }) catch |err| {
            log.warn("failed to queue grid line move: {}", .{err});
        };
    }

    fn handleEvent(self_ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, actions: *types.UiActionQueue) bool {
        const self: *GridDividerComponent = @ptrCast(@alignCast(self_ptr));
        switch (event.type) {
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (event.button.button != c.SDL_BUTTON_LEFT) return false;
                // A press while dragging: the release went to someone else.
                self.endDrag(actions);
                const x: c_int = @intFromFloat(event.button.x);
                const y: c_int = @intFromFloat(event.button.y);
                const prev = self.last_press;
                self.last_press = grabAt(host, x, y);
                const grab = self.last_press orelse return false;
                self.setHover(grab);
                if (event.button.clicks >= 2 and sameGrab(prev, grab)) {
                    actions.append(.ResetGridLines) catch |err| {
                        log.warn("failed to queue grid line reset: {}", .{err});
                    };
                    return true;
                }
                const at = host.lines.edges(grab.axis)[grab.line];
                const pointer = if (grab.axis == .col) x else y;
                self.drag = .{ .grab = grab, .offset = pointer - at, .px = at };
                self.guard.markTransition();
                return true;
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                const x: c_int = @intFromFloat(event.motion.x);
                const y: c_int = @intFromFloat(event.motion.y);
                if (self.drag) |*drag| {
                    drag.px = (if (drag.grab.axis == .col) x else y) - drag.offset;
                    emit(actions, drag.*, false);
                    return true;
                }
                // A drag that started off the lines (a selection, a tile
                // being moved) passes over them untouched.
                if ((event.motion.state & c.SDL_BUTTON_LMASK) != 0) {
                    self.setHover(null);
                    return false;
                }
                const grab = grabAt(host, x, y);
                self.setHover(grab);
                return grab != null;
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => {
                if (event.button.button != c.SDL_BUTTON_LEFT) return false;
                const drag = self.drag orelse return false;
                self.drag = null;
                emit(actions, drag, true);
                self.guard.markTransition();
                self.setHover(grabAt(host, @intFromFloat(event.button.x), @intFromFloat(event.button.y)));
                return true;
            },
            c.SDL_EVENT_WINDOW_MOUSE_LEAVE => {
                if (self.drag == null) self.setHover(null);
                return false;
            },
            else => return false,
        }
    }

    fn hitTest(self_ptr: *anyopaque, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const self: *GridDividerComponent = @ptrCast(@alignCast(self_ptr));
        return self.drag != null or grabAt(host, x, y) != null;
    }

    fn endDrag(self: *GridDividerComponent, actions: *types.UiActionQueue) void {
        const drag = self.drag orelse return;
        self.drag = null;
        emit(actions, drag, true);
        self.guard.markTransition();
    }

    fn update(self_ptr: *anyopaque, host: *const types.UiHost, actions: *types.UiActionQueue) void {
        const self: *GridDividerComponent = @ptrCast(@alignCast(self_ptr));
        const live = host.view_mode == .Grid;
        if (self.hover) |h| if (!live or !h.fits(&host.lines)) self.setHover(null);
        const drag = self.drag orelse return;
        // The release went to someone else (SDL knows the button is up), the
        // grid changed shape or left the screen: end the drag where it is, so
        // the terminals get their final size.
        const held = (c.SDL_GetMouseState(null, null) & c.SDL_BUTTON_LMASK) != 0;
        if (held and live and drag.grab.fits(&host.lines)) return;
        self.endDrag(actions);
    }

    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, _: *types.UiAssets) void {
        const self: *GridDividerComponent = @ptrCast(@alignCast(self_ptr));
        defer self.guard.markDrawn();
        if (host.view_mode != .Grid) return;
        const grab = if (self.drag) |d| d.grab else self.hover orelse return;
        const lines = &host.lines;
        if (!grab.fits(lines)) return;
        const at = lines.edges(grab.axis)[grab.line];
        const w = dpi.scale(highlight_pt, host.ui_scale);
        const bar: c.SDL_FRect = switch (grab.axis) {
            .col => .{ .x = @floatFromInt(at - @divFloor(w, 2)), .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(lines.ys[lines.rows]) },
            .row => .{ .x = 0, .y = @floatFromInt(at - @divFloor(w, 2)), .w = @floatFromInt(lines.xs[lines.cols]), .h = @floatFromInt(w) },
        };
        const accent = host.theme.accent;
        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetRenderDrawColor(renderer, accent.r, accent.g, accent.b, if (self.drag != null) 255 else 170);
        _ = c.SDL_RenderFillRect(renderer, &bar);
    }

    fn wantsFrame(self_ptr: *anyopaque, _: *const types.UiHost) bool {
        const self: *GridDividerComponent = @ptrCast(@alignCast(self_ptr));
        return self.guard.wantsFrame();
    }

    fn deinitComp(self_ptr: *anyopaque, _: *c.SDL_Renderer) void {
        const self: *GridDividerComponent = @ptrCast(@alignCast(self_ptr));
        if (self.resize_ew) |cur| c.SDL_DestroyCursor(cur);
        if (self.resize_ns) |cur| c.SDL_DestroyCursor(cur);
        self.allocator.destroy(self);
    }

    const vtable = UiComponent.VTable{
        .handleEvent = handleEvent,
        .hitTest = hitTest,
        .update = update,
        .render = render,
        .wantsFrame = wantsFrame,
        .deinit = deinitComp,
    };
};

fn expectGrab(axis: types.Axis, line: usize, got: ?Grab) !void {
    const grab = got orelse return error.TestExpectedGrab;
    try std.testing.expectEqual(axis, grab.axis);
    try std.testing.expectEqual(line, grab.line);
}

test "lineAt grabs an inner line within its band, the nearer one where two cross" {
    const lines = types.GridLines.equal(3, 2, 1200, 800); // lines at x 400, 800; y 400
    try expectGrab(.col, 1, lineAt(&lines, 403, 100, 8));
    try expectGrab(.col, 2, lineAt(&lines, 792, 700, 8));
    try expectGrab(.row, 1, lineAt(&lines, 1000, 396, 8));
    // A column line runs the full height, across the row line.
    try expectGrab(.col, 1, lineAt(&lines, 400, 400 + 9, 8));
    // Where they cross, the nearer wins.
    try expectGrab(.row, 1, lineAt(&lines, 405, 401, 8));
    try expectGrab(.col, 1, lineAt(&lines, 401, 405, 8));
    // Outside every band, on the outer edges, or outside the grid: nothing.
    try std.testing.expect(lineAt(&lines, 409, 100, 8) == null);
    try std.testing.expect(lineAt(&lines, 3, 100, 8) == null);
    try std.testing.expect(lineAt(&lines, 1199, 100, 8) == null);
    try std.testing.expect(lineAt(&lines, 400, 800, 8) == null);
    try std.testing.expect(lineAt(&lines, -1, 400, 8) == null);
    // One tile: no inner lines at all.
    try std.testing.expect(lineAt(&types.GridLines.equal(1, 1, 1200, 800), 600, 400, 8) == null);
}

test "a press on a line drags it from where it was grabbed; a double-click resets" {
    const allocator = std.testing.allocator;
    const self = try GridDividerComponent.init(allocator);
    defer GridDividerComponent.deinitComp(self, undefined);
    var actions = types.UiActionQueue.init(allocator);
    defer actions.deinit();
    const host = types.UiHost{
        .now_ms = 0,
        .window_w = 1200,
        .window_h = 800,
        .ui_scale = 1.0,
        .grid_cols = 3,
        .grid_rows = 2,
        .lines = types.GridLines.equal(3, 2, 1200, 800),
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Grid,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &.{},
        .theme = undefined,
    };
    const ptr: *anyopaque = self;
    var ev: c.SDL_Event = undefined;

    // Pressed 3px right of the first column line: consumed, nothing moves yet.
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_DOWN, .button = c.SDL_BUTTON_LEFT, .clicks = 1, .x = 403, .y = 100 } };
    try std.testing.expect(GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    try std.testing.expect(actions.pop() == null);
    // Dragged: the line follows, keeping the 3px grab offset.
    ev = .{ .motion = .{ .type = c.SDL_EVENT_MOUSE_MOTION, .state = c.SDL_BUTTON_LMASK, .x = 303, .y = 500 } };
    try std.testing.expect(GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    try std.testing.expectEqual(types.GridLineMove{ .axis = .col, .line = 1, .px = 300, .done = false }, actions.pop().?.MoveGridLine);
    // Released: the last move, marked done.
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_UP, .button = c.SDL_BUTTON_LEFT, .clicks = 1, .x = 290, .y = 500 } };
    try std.testing.expect(GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    try std.testing.expectEqual(types.GridLineMove{ .axis = .col, .line = 1, .px = 300, .done = true }, actions.pop().?.MoveGridLine);

    // A double-click whose first click was in a tile is not a reset: a drag.
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_DOWN, .button = c.SDL_BUTTON_LEFT, .clicks = 1, .x = 1000, .y = 300 } };
    try std.testing.expect(!GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_DOWN, .button = c.SDL_BUTTON_LEFT, .clicks = 2, .x = 1000, .y = 398 } };
    try std.testing.expect(GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    try std.testing.expect(actions.pop() == null);
    try std.testing.expect(self.drag != null);
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_UP, .button = c.SDL_BUTTON_LEFT, .clicks = 2, .x = 1000, .y = 398 } };
    try std.testing.expect(GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    _ = actions.pop(); // the drag's (unmoved) done
    // Both clicks on the row line: the shape resets, no drag.
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_DOWN, .button = c.SDL_BUTTON_LEFT, .clicks = 3, .x = 1000, .y = 399 } };
    try std.testing.expect(GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    try std.testing.expect(actions.pop().? == .ResetGridLines);
    try std.testing.expect(self.drag == null);

    // A drag that started inside a tile crosses a line untouched.
    ev = .{ .motion = .{ .type = c.SDL_EVENT_MOUSE_MOTION, .state = c.SDL_BUTTON_LMASK, .x = 400, .y = 100 } };
    try std.testing.expect(!GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    // Presses off the lines, and any press in full view, are the tiles'.
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_DOWN, .button = c.SDL_BUTTON_LEFT, .clicks = 1, .x = 600, .y = 100 } };
    try std.testing.expect(!GridDividerComponent.handleEvent(ptr, &host, &ev, &actions));
    var full = host;
    full.view_mode = .Full;
    ev = .{ .button = .{ .type = c.SDL_EVENT_MOUSE_BUTTON_DOWN, .button = c.SDL_BUTTON_LEFT, .clicks = 1, .x = 400, .y = 100 } };
    try std.testing.expect(!GridDividerComponent.handleEvent(ptr, &full, &ev, &actions));
    try std.testing.expect(actions.pop() == null);
}
