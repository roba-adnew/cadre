const std = @import("std");
const c = @import("../../c.zig");
const types = @import("../types.zig");
const colors = @import("../../colors.zig");
const UiComponent = @import("../component.zig").UiComponent;
const HelpOverlayComponent = @import("help_overlay.zig").HelpOverlayComponent;
const WorktreeOverlayComponent = @import("worktree_overlay.zig").WorktreeOverlayComponent;
const RecentFoldersOverlayComponent = @import("recent_folders_overlay.zig").RecentFoldersOverlayComponent;
const HiddenIndicatorComponent = @import("hidden_indicator.zig").HiddenIndicatorComponent;
const VoicePillComponent = @import("voice_pill.zig").VoicePillComponent;

const expanding_overlay = @import("expanding_overlay.zig");
const ExpandingOverlay = expanding_overlay.ExpandingOverlay;
const geom = @import("../../geom.zig");
const pane_frame = @import("../../render/pane_frame.zig");
const dpi = @import("../../dpi.zig");
const easing = @import("../../anim/easing.zig");
const primitives = @import("../../gfx/primitives.zig");
const icons = @import("../../gfx/icons.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;

// Pill geometry shared by every pill (see expanding_overlay).
const pill_margin: c_int = 20;
const pill_size = expanding_overlay.pill_size;
const pill_gap = expanding_overlay.pill_gap;
// The tray icon: half a pill, set in from the corner.
const tray_margin: c_int = 12;
const tray_size: c_int = 20;
/// Clear of the name bar and the state box at its right end.
const tray_top: c_int = pane_frame.bar_max_pt + 4;
// The live pane's orange in the app icon (Cadre Dispatch's accent).
const live_pane = c.SDL_Color{ .r = 0xFF, .g = 0xA6, .b = 0x2B, .a = 255 };
const reveal_duration_ms: i64 = 180;

/// A slide in (1) or out (0) over `reveal_duration_ms`.
const Reveal = struct {
    from: f32 = 0,
    target: f32 = 0,
    start_ms: i64 = 0,

    fn at(self: Reveal, now: i64) f32 {
        const elapsed = @as(f32, @floatFromInt(now - self.start_ms));
        const t = @min(1.0, elapsed / @as(f32, @floatFromInt(reveal_duration_ms)));
        return self.from + (self.target - self.from) * easing.easeInOutCubic(t);
    }

    /// True when the target changed.
    fn set(self: *Reveal, target: f32, now: i64) bool {
        if (self.target == target) return false;
        self.from = self.at(now);
        self.target = target;
        self.start_ms = now;
        return true;
    }
};

/// The top-right corner: a tray icon that, hovered, slides in the voice pill,
/// the even-lines pill (puts the grid's lines back to even spacing) and a
/// menu pill; the menu pill, hovered, slides the other pills (help, recent
/// folders, worktree, hidden terminals) out from under it.
pub const PillGroupComponent = struct {
    allocator: std.mem.Allocator,
    help: *HelpOverlayComponent,
    recent_folders: *RecentFoldersOverlayComponent,
    worktree: *WorktreeOverlayComponent,
    hidden_indicator: *HiddenIndicatorComponent,
    voice: *VoicePillComponent,
    last_help_state: ExpandingOverlay.State = .Closed,
    last_recent_folders_state: ExpandingOverlay.State = .Closed,
    last_worktree_state: ExpandingOverlay.State = .Closed,
    strip: Reveal = .{},
    menu: Reveal = .{},
    /// The menu pill's place in the strip (it never expands).
    menu_pill: ExpandingOverlay = ExpandingOverlay.init(0, pill_margin, pill_size, pill_size, 1),
    /// The even-lines pill's place, between the voice and menu pills; there
    /// only while the grid has lines (more than one tile).
    even_pill: ExpandingOverlay = ExpandingOverlay.init(0, pill_margin, pill_size, pill_size, 1),
    even_available: bool = false,
    even_hovered: bool = false,
    /// How many pills the strip shows itself, and how many are behind the menu.
    top_slots: usize = 1,
    menu_slots: usize = 1,
    tray_hovered: bool = false,
    strip_hovered: bool = false,
    menu_hovered: bool = false,
    menu_band_hovered: bool = false,
    first_frame: FirstFrameGuard = .{},

    pub fn create(
        allocator: std.mem.Allocator,
        help: *HelpOverlayComponent,
        recent_folders: *RecentFoldersOverlayComponent,
        worktree: *WorktreeOverlayComponent,
        hidden_indicator: *HiddenIndicatorComponent,
        voice: *VoicePillComponent,
    ) !UiComponent {
        const comp = try allocator.create(PillGroupComponent);
        comp.* = .{
            .allocator = allocator,
            .help = help,
            .recent_folders = recent_folders,
            .worktree = worktree,
            .hidden_indicator = hidden_indicator,
            .voice = voice,
        };
        // Above the pills behind the menu, which slide out from under it.
        return UiComponent{
            .ptr = comp,
            .vtable = &vtable,
            .z_index = 1001,
        };
    }

    fn deinit(self_ptr: *anyopaque, _: *c.SDL_Renderer) void {
        const self: *PillGroupComponent = @ptrCast(@alignCast(self_ptr));
        self.allocator.destroy(self);
    }

    fn trayRect(host: *const types.UiHost) geom.Rect {
        const m = dpi.scale(tray_margin, host.ui_scale);
        const sz = dpi.scale(tray_size, host.ui_scale);
        return .{ .x = host.window_w - m - sz, .y = dpi.scale(tray_top, host.ui_scale), .w = sz, .h = sz };
    }

    /// The icon plus the gap between it and the window's corner, so a pointer
    /// thrown into the corner still lands on the tray.
    fn trayHitRect(host: *const types.UiHost) geom.Rect {
        const r = trayRect(host);
        return .{ .x = r.x, .y = 0, .w = host.window_w - r.x, .h = r.y + r.h };
    }

    const Panes = struct { at: c_int, side: c_int, gap: c_int };

    /// The icon's 2x2 panes on a `w`-wide tile: where the first starts, a
    /// pane's side and the gap between two. From Cadre Dispatch's drawing (a
    /// 20.6-unit tile, 5.5-unit panes 1 apart), with the gap widened a pixel
    /// where that is what centres the panes.
    fn trayPanes(w: c_int) Panes {
        const side = @divFloor(w * 55 + 103, 206);
        var gap: c_int = @max(1, @divFloor(w * 10 + 103, 206));
        if (@mod(w - gap, 2) != 0) gap += 1;
        return .{ .at = @divFloor(w - side * 2 - gap, 2), .side = side, .gap = gap };
    }

    /// The band `slots` pills from the right edge live in.
    fn bandRect(host: *const types.UiHost, slots: usize) geom.Rect {
        const n: c_int = @intCast(@max(slots, 1));
        const w = dpi.scale(2 * pill_margin + n * pill_size + (n - 1) * pill_gap, host.ui_scale);
        const h = dpi.scale(pill_size + 2 * pill_margin, host.ui_scale);
        return .{ .x = host.window_w - w, .y = 0, .w = w, .h = h };
    }

    /// The band the revealed pills live in; leaving it slides them away.
    fn stripRect(self: *const PillGroupComponent, host: *const types.UiHost) geom.Rect {
        return bandRect(host, self.top_slots + if (self.menu.target > 0) self.menu_slots else 0);
    }

    fn menuRect(self: *const PillGroupComponent, host: *const types.UiHost) geom.Rect {
        return self.menu_pill.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
    }

    fn evenRect(self: *const PillGroupComponent, host: *const types.UiHost) ?geom.Rect {
        if (!self.even_available or self.strip.target == 0) return null;
        return self.even_pill.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
    }

    fn onEven(self: *const PillGroupComponent, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const r = self.evenRect(host) orelse return false;
        return geom.containsPoint(r, x, y);
    }

    /// The menu pill and the pills behind it; leaving it slides them back.
    fn menuBandRect(self: *const PillGroupComponent, host: *const types.UiHost) geom.Rect {
        var band = bandRect(host, self.top_slots + self.menu_slots);
        const menu = self.menuRect(host);
        band.w = menu.x + menu.w + dpi.scale(@divFloor(pill_gap, 2), host.ui_scale) - band.x;
        return band;
    }

    fn setStrip(self: *PillGroupComponent, target: f32, now: i64) void {
        if (self.strip.set(target, now)) self.first_frame.markTransition();
    }

    fn setMenu(self: *PillGroupComponent, target: f32, now: i64) void {
        if (self.menu.set(target, now)) self.first_frame.markTransition();
    }

    fn anyOverlayOpen(self: *const PillGroupComponent) bool {
        return self.help.overlay.state != .Closed or
            self.recent_folders.overlay.state != .Closed or
            self.worktree.overlay.state != .Closed;
    }

    fn handleEvent(self_ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, actions: *types.UiActionQueue) bool {
        const self: *PillGroupComponent = @ptrCast(@alignCast(self_ptr));
        switch (event.type) {
            c.SDL_EVENT_MOUSE_MOTION => {
                const mx: c_int = @intFromFloat(event.motion.x);
                const my: c_int = @intFromFloat(event.motion.y);
                self.tray_hovered = geom.containsPoint(trayHitRect(host), mx, my);
                self.strip_hovered = geom.containsPoint(self.stripRect(host), mx, my);
                self.menu_hovered = self.strip.target > 0 and geom.containsPoint(self.menuRect(host), mx, my);
                self.menu_band_hovered = geom.containsPoint(self.menuBandRect(host), mx, my);
                self.even_hovered = self.onEven(host, mx, my);
                if (self.tray_hovered or (self.strip.target > 0 and self.strip_hovered)) self.setStrip(1, host.now_ms);
                if (self.menu_hovered) self.setMenu(1, host.now_ms);
                return false;
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                const mx: c_int = @intFromFloat(event.button.x);
                const my: c_int = @intFromFloat(event.button.y);
                if (self.strip.target == 0 and geom.containsPoint(trayHitRect(host), mx, my)) {
                    self.setStrip(1, host.now_ms);
                    return true;
                }
                if (self.strip.target > 0 and geom.containsPoint(self.menuRect(host), mx, my)) {
                    self.setMenu(1, host.now_ms);
                    return true;
                }
                if (self.onEven(host, mx, my)) {
                    actions.append(.ResetGridLines) catch |err| {
                        std.log.scoped(.pill_group).warn("failed to queue the grid line reset: {}", .{err});
                    };
                    return true;
                }
            },
            c.SDL_EVENT_WINDOW_MOUSE_LEAVE => {
                self.tray_hovered = false;
                self.strip_hovered = false;
                self.menu_hovered = false;
                self.menu_band_hovered = false;
                self.even_hovered = false;
            },
            else => {},
        }
        return false;
    }

    fn hitTest(self_ptr: *anyopaque, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const self: *PillGroupComponent = @ptrCast(@alignCast(self_ptr));
        if (self.strip.target == 0) return geom.containsPoint(trayHitRect(host), x, y);
        return geom.containsPoint(self.menuRect(host), x, y) or self.onEven(host, x, y);
    }

    /// Pack the visible pills into consecutive slots (slot 0 = rightmost) so a
    /// hidden pill never leaves a gap: the voice pill (only when voice is
    /// installed), the even-lines pill (only when the grid has lines) and the
    /// menu pill, then behind the menu help (always),
    /// recent folders (with history), worktree (on git) and the hidden
    /// indicator (when something is hidden).
    fn assignSlots(self: *PillGroupComponent, host: *const types.UiHost) void {
        var slot: usize = 0;
        if (host.voice_on != null) {
            self.voice.overlay.slot = slot;
            slot += 1;
        }
        self.even_available = host.grid_cols * host.grid_rows > 1;
        if (self.even_available) {
            self.even_pill.slot = slot;
            slot += 1;
        }
        self.menu_pill.slot = slot;
        slot += 1;
        self.top_slots = slot;
        self.help.overlay.slot = slot;
        slot += 1;
        if (self.recent_folders.all_folders.items.len > 0) {
            self.recent_folders.overlay.slot = slot;
            slot += 1;
        }
        if (self.worktree.available or self.worktree.creating or self.worktree.confirming_removal) {
            self.worktree.overlay.slot = slot;
            slot += 1;
        }
        if (types.hiddenCount(host.sessions) > 0) {
            self.hidden_indicator.overlay.slot = slot;
            slot += 1;
        }
        self.menu_slots = slot - self.top_slots;
    }

    fn update(self_ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *PillGroupComponent = @ptrCast(@alignCast(self_ptr));
        self.assignSlots(host);

        const help_state = self.help.overlay.state;
        const recent_folders_state = self.recent_folders.overlay.state;
        const worktree_state = self.worktree.overlay.state;

        const help_started_expanding = self.last_help_state != .Expanding and help_state == .Expanding;
        const recent_folders_started_expanding = self.last_recent_folders_state != .Expanding and recent_folders_state == .Expanding;
        const worktree_started_expanding = self.last_worktree_state != .Expanding and worktree_state == .Expanding;

        // When one overlay starts expanding, collapse the others
        if (help_started_expanding) {
            if (recent_folders_state == .Open or recent_folders_state == .Expanding) {
                self.recent_folders.overlay.startCollapsing(host.now_ms);
            }
            if (worktree_state == .Open or worktree_state == .Expanding) {
                self.worktree.overlay.startCollapsing(host.now_ms);
            }
        }

        if (recent_folders_started_expanding) {
            if (help_state == .Open or help_state == .Expanding) {
                self.help.overlay.startCollapsing(host.now_ms);
            }
            if (worktree_state == .Open or worktree_state == .Expanding) {
                self.worktree.overlay.startCollapsing(host.now_ms);
            }
        }

        if (worktree_started_expanding) {
            if (help_state == .Open or help_state == .Expanding) {
                self.help.overlay.startCollapsing(host.now_ms);
            }
            if (recent_folders_state == .Open or recent_folders_state == .Expanding) {
                self.recent_folders.overlay.startCollapsing(host.now_ms);
            }
        }

        self.last_help_state = help_state;
        self.last_recent_folders_state = recent_folders_state;
        self.last_worktree_state = worktree_state;

        // Slide the strip, and the pills behind the menu, away once the pointer
        // has left them and nothing is open. Hover comes from motion events:
        // the per-frame host carries no pointer.
        if (self.anyOverlayOpen()) {
            self.setStrip(1, host.now_ms);
            self.setMenu(1, host.now_ms);
        } else {
            if (!self.tray_hovered and !self.strip_hovered) self.setStrip(0, host.now_ms);
            if (!self.menu_band_hovered) self.setMenu(0, host.now_ms);
        }
        if (self.strip.target == 0) self.setMenu(0, host.now_ms);
        // Per window: each window's pills slide on their own.
        const strip = self.strip.at(host.now_ms);
        const behind_menu = strip * self.menu.at(host.now_ms);
        self.voice.overlay.shown = strip;
        self.even_pill.shown = strip;
        self.menu_pill.shown = strip;
        self.help.overlay.shown = behind_menu;
        self.recent_folders.overlay.shown = behind_menu;
        self.worktree.overlay.shown = behind_menu;
        self.hidden_indicator.overlay.shown = behind_menu;
    }

    /// A pill this group draws itself (the menu and even-lines pills), as
    /// the other pills are drawn. Null when it is off the window.
    fn pillFace(host: *const types.UiHost, renderer: *c.SDL_Renderer, rect: geom.Rect, tinted: bool) ?geom.Rect {
        if (rect.x >= host.window_w) return null;
        const theme = host.theme;
        const radius: c_int = 8;
        const fill = theme.surface(2);
        _ = c.SDL_SetRenderDrawColor(renderer, fill.r, fill.g, fill.b, 245);
        primitives.fillRoundedRect(renderer, rect, radius);
        if (tinted) {
            const tint = theme.hoverOverlay();
            _ = c.SDL_SetRenderDrawColor(renderer, tint.r, tint.g, tint.b, tint.a);
            primitives.fillRoundedRect(renderer, rect, radius);
        }
        _ = c.SDL_SetRenderDrawColor(renderer, theme.accent.r, theme.accent.g, theme.accent.b, 255);
        primitives.drawRoundedBorder(renderer, rect, radius);
        const inset = @divFloor(rect.w, 5);
        return .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - 2 * inset, .h = rect.h - 2 * inset };
    }

    /// The menu pill, tinted while the pills behind it are out, and the
    /// even-lines pill.
    fn renderOwnPills(self: *const PillGroupComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer) void {
        if (pillFace(host, renderer, self.menuRect(host), self.menu_hovered or self.menu.target > 0)) |icon| {
            icons.menu(renderer, icon, host.theme.foreground);
        }
        if (!self.even_available) return;
        const even = self.even_pill.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
        if (pillFace(host, renderer, even, self.even_hovered)) |icon| {
            icons.evenGrid(renderer, icon, host.theme.foreground);
        }
    }

    /// Cadre Dispatch's toolbar icon, the app icon cut down to a glyph: a
    /// rounded frame in the dim text tone around 2x2 panes, the live one in
    /// its orange and the rest in the frame's tone at 55%. Fades out as the
    /// pills slide in.
    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, _: *types.UiAssets) void {
        const self: *PillGroupComponent = @ptrCast(@alignCast(self_ptr));
        defer self.first_frame.markDrawn();
        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        self.renderOwnPills(host, renderer);
        const alpha_f = 1.0 - self.strip.at(host.now_ms);
        if (alpha_f <= 0.01) return;
        const alpha: u8 = @intFromFloat(alpha_f * 255.0);
        const r = trayRect(host);
        const theme = host.theme;
        const frame = theme.chromeTextDim();
        const radius = @divFloor(r.w, 4);

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        if (self.tray_hovered) {
            const tint = theme.hoverOverlay();
            _ = c.SDL_SetRenderDrawColor(renderer, tint.r, tint.g, tint.b, @intFromFloat(alpha_f * @as(f32, @floatFromInt(tint.a))));
            primitives.fillRoundedRect(renderer, r, radius);
        }
        // The drawing's 1.6-unit stroke on its 20.6-unit tile.
        const stroke: c_int = @max(1, @divFloor(r.w * 16 + 103, 206));
        primitives.drawThickBorder(renderer, r, stroke, radius, .{ .r = frame.r, .g = frame.g, .b = frame.b, .a = alpha });

        const panes = trayPanes(r.w);
        const pane_at = [_]c_int{ panes.at, panes.at + panes.side + panes.gap };
        for (pane_at, 0..) |dy, row| {
            for (pane_at, 0..) |dx, col| {
                if (row == 0 and col == 0) {
                    _ = c.SDL_SetRenderDrawColor(renderer, live_pane.r, live_pane.g, live_pane.b, alpha);
                } else {
                    _ = c.SDL_SetRenderDrawColor(renderer, frame.r, frame.g, frame.b, @intFromFloat(alpha_f * 0.55 * 255.0));
                }
                primitives.fillRoundedRect(renderer, .{ .x = r.x + dx, .y = r.y + dy, .w = panes.side, .h = panes.side }, @divFloor(r.w, 20));
            }
        }
    }

    fn wantsFrame(self_ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *PillGroupComponent = @ptrCast(@alignCast(self_ptr));
        const animating = self.strip.at(host.now_ms) != self.strip.target or self.menu.at(host.now_ms) != self.menu.target;
        return animating or self.first_frame.wantsFrame();
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        deinit(self_ptr, renderer);
    }

    const vtable = UiComponent.VTable{
        .handleEvent = handleEvent,
        .hitTest = hitTest,
        .update = update,
        .render = render,
        .deinit = deinitComp,
        .wantsFrame = wantsFrame,
    };
};

test "the tray icon's panes are centred at every scale" {
    for ([_]c_int{ 20, 30, 40, 60 }) |w| {
        const p = PillGroupComponent.trayPanes(w);
        try std.testing.expect(p.side > 0 and p.gap > 0 and p.at > 0);
        try std.testing.expectEqual(w, p.at * 2 + p.side * 2 + p.gap);
    }
    // 1x and 2x: the drawing's proportions, to the pixel.
    try std.testing.expectEqual(PillGroupComponent.Panes{ .at = 4, .side = 5, .gap = 2 }, PillGroupComponent.trayPanes(20));
    try std.testing.expectEqual(PillGroupComponent.Panes{ .at = 8, .side = 11, .gap = 2 }, PillGroupComponent.trayPanes(40));
}

test "the gap between the tray icon and the window's corner counts as the tray" {
    const theme = colors.Theme.default();
    const host = types.UiHost{
        .now_ms = 0,
        .window_w = 1200,
        .window_h = 800,
        .ui_scale = 1.0,
        .grid_cols = 1,
        .grid_rows = 1,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Grid,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &.{},
        .theme = &theme,
    };
    const icon = PillGroupComponent.trayRect(&host);
    try std.testing.expectEqual(@as(c_int, tray_size), icon.w); // the size is unchanged
    try std.testing.expectEqual(@as(c_int, tray_top), icon.y);
    try std.testing.expectEqual(@as(c_int, 1200 - tray_margin), icon.x + icon.w);
    const hit = PillGroupComponent.trayHitRect(&host);
    try std.testing.expect(geom.containsPoint(hit, 1199, 0)); // the very corner
    try std.testing.expect(geom.containsPoint(hit, icon.x, icon.y + icon.h - 1));
    try std.testing.expect(!geom.containsPoint(hit, icon.x - 1, icon.y));
    try std.testing.expect(!geom.containsPoint(hit, icon.x, icon.y + icon.h));
}

test "pill strip stays revealed after the pointer leaves the tray for a pill" {
    const alloc = std.testing.allocator;
    var help = HelpOverlayComponent{ .allocator = alloc };
    var recent = RecentFoldersOverlayComponent{ .allocator = alloc };
    var worktree = WorktreeOverlayComponent{ .allocator = alloc };
    var hidden = HiddenIndicatorComponent{ .allocator = alloc, .switcher = undefined };
    var voice = VoicePillComponent{ .allocator = alloc };
    var group = PillGroupComponent{ .allocator = alloc, .help = &help, .recent_folders = &recent, .worktree = &worktree, .hidden_indicator = &hidden, .voice = &voice };
    var queue = types.UiActionQueue.init(alloc);
    defer queue.deinit();
    const theme = colors.Theme.default();
    var host = types.UiHost{
        .now_ms = 0,
        .window_w = 1200,
        .window_h = 800,
        .ui_scale = 1.0,
        .grid_cols = 1,
        .grid_rows = 1,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Grid,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &.{},
        .theme = &theme,
    };
    var ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;

    // Hover the tray, then move onto the first pill (left of and below it).
    const tray = PillGroupComponent.trayRect(&host);
    ev.motion.x = @floatFromInt(tray.x + 2);
    ev.motion.y = @floatFromInt(tray.y + 2);
    _ = PillGroupComponent.handleEvent(&group, &host, &ev, &queue);
    PillGroupComponent.update(&group, &host, &queue);
    ev.motion.x = @floatFromInt(host.window_w - 40);
    ev.motion.y = 50;
    _ = PillGroupComponent.handleEvent(&group, &host, &ev, &queue);
    host.now_ms = 1000;
    PillGroupComponent.update(&group, &host, &queue);
    try std.testing.expectEqual(@as(f32, 1), group.strip.target);

    // Leaving the strip slides it away.
    ev.motion.x = 10;
    ev.motion.y = 400;
    _ = PillGroupComponent.handleEvent(&group, &host, &ev, &queue);
    PillGroupComponent.update(&group, &host, &queue);
    try std.testing.expectEqual(@as(f32, 0), group.strip.target);
}

test "the menu pill slides out the pills behind it until the pointer leaves them" {
    const alloc = std.testing.allocator;
    var help = HelpOverlayComponent{ .allocator = alloc };
    var recent = RecentFoldersOverlayComponent{ .allocator = alloc };
    var worktree = WorktreeOverlayComponent{ .allocator = alloc };
    var hidden = HiddenIndicatorComponent{ .allocator = alloc, .switcher = undefined };
    var voice = VoicePillComponent{ .allocator = alloc };
    var group = PillGroupComponent{ .allocator = alloc, .help = &help, .recent_folders = &recent, .worktree = &worktree, .hidden_indicator = &hidden, .voice = &voice };
    var queue = types.UiActionQueue.init(alloc);
    defer queue.deinit();
    const theme = colors.Theme.default();
    var host = types.UiHost{
        .now_ms = 0,
        .window_w = 1200,
        .window_h = 800,
        .ui_scale = 1.0,
        .grid_cols = 1,
        .grid_rows = 1,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Grid,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &.{},
        .theme = &theme,
        .voice_on = true,
    };
    var ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    const move = struct {
        fn to(g: *PillGroupComponent, h: *types.UiHost, e: *c.SDL_Event, q: *types.UiActionQueue, r: geom.Rect) void {
            e.motion.x = @floatFromInt(r.x + @divFloor(r.w, 2));
            e.motion.y = @floatFromInt(r.y + @divFloor(r.h, 2));
            _ = PillGroupComponent.handleEvent(g, h, e, q);
            PillGroupComponent.update(g, h, q);
            h.now_ms += 1000; // let the slide finish
            PillGroupComponent.update(g, h, q);
        }
    }.to;

    // The tray brings the voice and menu pills; the rest stay behind the menu.
    move(&group, &host, &ev, &queue, PillGroupComponent.trayRect(&host));
    try std.testing.expectEqual(@as(f32, 1), group.strip.target);
    try std.testing.expectEqual(@as(f32, 0), group.menu.target);
    try std.testing.expect(help.overlay.rect(host.now_ms, host.window_w, host.window_h, 1.0).x >= host.window_w);

    // The menu pill brings them out, left of it.
    const menu = group.menuRect(&host);
    move(&group, &host, &ev, &queue, menu);
    try std.testing.expectEqual(@as(f32, 1), group.menu.target);
    try std.testing.expect(help.overlay.rect(host.now_ms, host.window_w, host.window_h, 1.0).x + pill_size <= menu.x);

    // Another window's pill group, not hovered, leaves these pills alone.
    var help2 = HelpOverlayComponent{ .allocator = alloc };
    var recent2 = RecentFoldersOverlayComponent{ .allocator = alloc };
    var worktree2 = WorktreeOverlayComponent{ .allocator = alloc };
    var hidden2 = HiddenIndicatorComponent{ .allocator = alloc, .switcher = undefined };
    var voice2 = VoicePillComponent{ .allocator = alloc };
    var group2 = PillGroupComponent{ .allocator = alloc, .help = &help2, .recent_folders = &recent2, .worktree = &worktree2, .hidden_indicator = &hidden2, .voice = &voice2 };
    PillGroupComponent.update(&group2, &host, &queue);
    try std.testing.expect(voice2.overlay.rect(host.now_ms, host.window_w, host.window_h, 1.0).x >= host.window_w);
    try std.testing.expect(voice.overlay.rect(host.now_ms, host.window_w, host.window_h, 1.0).x < host.window_w);

    // Onto the voice pill: still the strip, but out of the menu's band.
    move(&group, &host, &ev, &queue, voice.overlay.rect(host.now_ms, host.window_w, host.window_h, 1.0));
    try std.testing.expectEqual(@as(f32, 1), group.strip.target);
    try std.testing.expectEqual(@as(f32, 0), group.menu.target);
}

test "the even-lines pill sits between the voice and menu pills and resets the grid's lines" {
    const alloc = std.testing.allocator;
    var help = HelpOverlayComponent{ .allocator = alloc };
    var recent = RecentFoldersOverlayComponent{ .allocator = alloc };
    var worktree = WorktreeOverlayComponent{ .allocator = alloc };
    var hidden = HiddenIndicatorComponent{ .allocator = alloc, .switcher = undefined };
    var voice = VoicePillComponent{ .allocator = alloc };
    var group = PillGroupComponent{ .allocator = alloc, .help = &help, .recent_folders = &recent, .worktree = &worktree, .hidden_indicator = &hidden, .voice = &voice };
    var queue = types.UiActionQueue.init(alloc);
    defer queue.deinit();
    const theme = colors.Theme.default();
    var host = types.UiHost{
        .now_ms = 0,
        .window_w = 1200,
        .window_h = 800,
        .ui_scale = 1.0,
        .grid_cols = 3,
        .grid_rows = 2,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Grid,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &.{},
        .theme = &theme,
        .voice_on = true,
    };
    var ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    const tray = PillGroupComponent.trayRect(&host);
    ev.motion.x = @floatFromInt(tray.x + 2);
    ev.motion.y = @floatFromInt(tray.y + 2);
    _ = PillGroupComponent.handleEvent(&group, &host, &ev, &queue);
    PillGroupComponent.update(&group, &host, &queue);
    host.now_ms = 1000;
    PillGroupComponent.update(&group, &host, &queue);

    // Shown on the tray's hover, no menu needed: voice, then it, then the menu.
    try std.testing.expectEqual(@as(usize, 0), voice.overlay.slot);
    try std.testing.expectEqual(@as(usize, 1), group.even_pill.slot);
    try std.testing.expectEqual(@as(usize, 2), group.menu_pill.slot);
    const even = group.evenRect(&host) orelse return error.TestExpectedPill;
    try std.testing.expect(even.x + even.w <= host.window_w);
    try std.testing.expect(even.x > group.menuRect(&host).x);

    var press = std.mem.zeroes(c.SDL_Event);
    press.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    press.button.button = c.SDL_BUTTON_LEFT;
    press.button.x = @floatFromInt(even.x + @divFloor(even.w, 2));
    press.button.y = @floatFromInt(even.y + @divFloor(even.h, 2));
    try std.testing.expect(PillGroupComponent.handleEvent(&group, &host, &press, &queue));
    const action = queue.pop() orelse return error.TestExpectedAction;
    try std.testing.expect(action == .ResetGridLines);

    // One tile has no lines: no pill, and the menu moves up next to voice.
    host.grid_cols = 1;
    host.grid_rows = 1;
    PillGroupComponent.update(&group, &host, &queue);
    try std.testing.expect(group.evenRect(&host) == null);
    try std.testing.expectEqual(@as(usize, 1), group.menu_pill.slot);
}
