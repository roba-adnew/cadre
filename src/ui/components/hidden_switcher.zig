const std = @import("std");
const c = @import("../../c.zig");
const types = @import("../types.zig");
const component = @import("../component.zig");
const colors = @import("../../colors.zig");
const geom = @import("../../geom.zig");
const dpi = @import("../../dpi.zig");
const primitives = @import("../../gfx/primitives.zig");
const search_utils = @import("search_utils.zig");
const scrollbar = @import("scrollbar.zig");
const grid_layout = @import("../../app/grid_layout.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;

const log = std.log.scoped(.hidden_switcher);

/// Every terminal a window can hold, so none is ever left off the list.
const max_entries = grid_layout.max_terminals;
/// Points the list moves per wheel step, like the fullscreen overlays.
const scroll_speed: c_int = 40;
/// Filter query cap. Folder-name searches never need more; bytes past this are dropped.
const query_cap = 128;

/// Modal picker listing hidden terminals (Cmd+J hides; this reveals). Opens on
/// Cmd+Shift+J and groups them by repo, the way Cadre Dispatch's agent picker
/// does: a heading with the folder's name, then each terminal there by its
/// agent's name ("shell" when no agent named it) with its status. Filters as
/// you type (folder or agent name), and reveals the selected one via a
/// RevealHiddenTerminal action.
pub const HiddenSwitcherComponent = struct {
    allocator: std.mem.Allocator,
    open: bool = false,
    selected: usize = 0,
    query_buf: [query_cap]u8 = undefined,
    query_len: usize = 0,
    /// How far the list is scrolled, in pixels. computeLayout clamps it.
    scroll: f32 = 0,
    bar: scrollbar.State = .{},
    first_frame: FirstFrameGuard = .{},

    pub const vtable = component.UiComponent.VTable{
        .handleEvent = handleEvent,
        .render = render,
        .hitTest = hitTest,
        .wantsFrame = wantsFrame,
    };

    fn query(self: *const HiddenSwitcherComponent) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    fn openMenu(self: *HiddenSwitcherComponent) void {
        self.open = true;
        self.selected = 0;
        self.query_len = 0;
        self.scroll = 0;
        self.first_frame.markTransition();
    }

    /// Open/close the menu from the top-right count pill. The pill only exists when
    /// something is hidden, so there's always at least one entry to show.
    pub fn toggle(self: *HiddenSwitcherComponent) void {
        if (self.open) self.close() else self.openMenu();
    }

    fn close(self: *HiddenSwitcherComponent) void {
        if (!self.open) return;
        self.open = false;
        self.selected = 0;
        self.query_len = 0;
        self.bar.deinit(); // its textures; it is drawn afresh on the next open
        // Force one frame so the scene under the modal redraws cleanly.
        self.first_frame.markTransition();
    }

    fn appendQuery(self: *HiddenSwitcherComponent, text: []const u8) void {
        const room = query_cap - self.query_len;
        const take = @min(room, text.len);
        @memcpy(self.query_buf[self.query_len .. self.query_len + take], text[0..take]);
        self.query_len += take;
        self.selected = 0;
        self.scroll = 0;
    }

    fn backspaceQuery(self: *HiddenSwitcherComponent) void {
        if (self.query_len == 0) return;
        // Drop one whole UTF-8 codepoint: back over continuation bytes (0b10xxxxxx).
        var i = self.query_len - 1;
        while (i > 0 and (self.query_buf[i] & 0xC0) == 0x80) i -= 1;
        self.query_len = i;
        self.selected = 0;
        self.scroll = 0;
    }

    fn basenameOf(info: types.SessionUiInfo) []const u8 {
        const b = info.cwd_basename orelse "~";
        return if (b.len == 0) "/" else b;
    }

    /// What a row is called under its repo's heading: the agent's name, or
    /// "shell" for a terminal no agent has named.
    fn rowName(info: types.SessionUiInfo) []const u8 {
        return info.agent_name orelse "shell";
    }

    /// Case-insensitive, with the exact bytes as tie-break so equal names end up together.
    fn orderText(a: []const u8, b: []const u8) std.math.Order {
        const folded = std.ascii.orderIgnoreCase(a, b);
        return if (folded != .eq) folded else std.mem.order(u8, a, b);
    }

    /// Repo first, then name: the order Cadre Dispatch lists agents in.
    fn rowLessThan(sessions: []const types.SessionUiInfo, a: usize, b: usize) bool {
        const by_repo = orderText(basenameOf(sessions[a]), basenameOf(sessions[b]));
        if (by_repo != .eq) return by_repo == .lt;
        const by_name = orderText(rowName(sessions[a]), rowName(sessions[b]));
        if (by_name != .eq) return by_name == .lt;
        return a < b;
    }

    /// Whether row `i` of `entries` is the first of its repo, so its heading goes above it.
    fn startsGroup(sessions: []const types.SessionUiInfo, entries: []const usize, i: usize) bool {
        if (i == 0) return true;
        return !std.mem.eql(u8, basenameOf(sessions[entries[i]]), basenameOf(sessions[entries[i - 1]]));
    }

    /// Empty `q` matches all; otherwise matches the folder or the agent name
    /// (case-insensitive substring), so typing "claude" or "cadre" both work.
    fn matchesQuery(info: types.SessionUiInfo, q: []const u8) bool {
        if (q.len == 0) return true;
        if (search_utils.findCaseInsensitive(basenameOf(info), q, 0) != null) return true;
        if (info.agent_name) |a| {
            if (search_utils.findCaseInsensitive(a, q, 0) != null) return true;
        }
        return false;
    }

    /// Collect indices of spawned-but-hidden sessions matching `q`, each repo's
    /// together (see rowLessThan).
    fn collectHidden(sessions: []const types.SessionUiInfo, q: []const u8, out: *[max_entries]usize) usize {
        var n: usize = 0;
        for (sessions, 0..) |info, i| {
            if (n >= max_entries) break;
            if (!info.isHidden()) continue;
            if (!matchesQuery(info, q)) continue;
            out[n] = i;
            n += 1;
        }
        std.mem.sort(usize, out[0..n], sessions, rowLessThan);
        return n;
    }

    /// Modal geometry, shared by render() and mouse hit-testing so clicks land on
    /// exactly what's drawn. `row_y` is each row's top: a repo's heading sits
    /// above its first row, so rows aren't evenly spaced. Headings start at
    /// `pad`, rows' names at `name_x`. The modal is never taller than the
    /// window: `list` is the part of it rows show in, and a longer list
    /// scrolls there (`row_y` is where rows lie once scrolled).
    const Layout = struct { modal: geom.Rect, pad: c_int, gap: c_int, title_h: c_int, search_h: c_int, row_h: c_int, radius: c_int, list: geom.Rect, metrics: scrollbar.Metrics, bar: ?scrollbar.Layout, close_w: c_int, name_x: c_int, row_y: [max_entries]c_int };

    /// `entries` are the filtered rows, as collectHidden returns them.
    fn computeLayout(host: *const types.UiHost, entries: []const usize, scroll: f32) Layout {
        const s = host.ui_scale;
        const pad = dpi.scale(16, s);
        const row_h = dpi.scale(34, s);
        const title_h = dpi.scale(26, s);
        const search_h = dpi.scale(30, s);
        const gap = dpi.scale(8, s);

        // Rows first, measured from the top of the list. The first heading is
        // shorter: the search bar above it already gives it room.
        var row_y: [max_entries]c_int = undefined;
        var list_h: c_int = 0;
        for (entries, 0..) |_, i| {
            if (startsGroup(host.sessions, entries, i)) list_h += dpi.scale(if (i == 0) 24 else 30, s);
            row_y[i] = list_h;
            list_h += row_h;
        }
        if (entries.len == 0) list_h = row_h; // one row reserved for "no matches"

        const modal_w = @min(dpi.scale(460, s), host.window_w - dpi.scale(80, s));
        const margin = dpi.scale(24, s);
        const chrome_h = pad + title_h + gap + search_h + gap + pad;
        const view_h = @min(list_h, @max(row_h, host.window_h - margin * 2 - chrome_h));
        const modal_h = chrome_h + view_h;
        const modal_x = @divFloor(host.window_w - modal_w, 2);
        // Upper third reads better than dead-center; the top always shows.
        const modal_y = @max(margin, @divFloor(host.window_h - modal_h, 3));
        const list = geom.Rect{ .x = modal_x, .y = modal_y + chrome_h - pad, .w = modal_w, .h = view_h };
        const metrics = scrollbar.Metrics.init(@floatFromInt(list_h), scroll, @floatFromInt(view_h));
        const scrolled: c_int = @intFromFloat(@round(metrics.offset));
        for (row_y[0..entries.len]) |*y| y.* += list.y - scrolled;
        return .{
            .modal = .{ .x = modal_x, .y = modal_y, .w = modal_w, .h = modal_h },
            .pad = pad,
            .gap = gap,
            .title_h = title_h,
            .search_h = search_h,
            .row_h = row_h,
            .radius = dpi.scale(10, s),
            .list = list,
            .metrics = metrics,
            .bar = scrollbar.computeLayout(list, s, metrics),
            .close_w = dpi.scale(24, s),
            .name_x = modal_x + pad + dpi.scale(16, s),
            .row_y = row_y,
        };
    }

    /// Square hit box of the per-row close X, flush with the row's right edge.
    fn closeRect(l: Layout, row: usize) geom.Rect {
        return .{
            .x = l.modal.x + l.modal.w - l.pad - l.close_w,
            .y = l.row_y[row] + @divFloor(l.row_h - l.close_w, 2),
            .w = l.close_w,
            .h = l.close_w,
        };
    }

    /// Which filtered row is under (x, y), or null if not over a row (a heading isn't one).
    fn rowAt(l: Layout, entries: []const usize, x: c_int, y: c_int) ?usize {
        if (!geom.containsPoint(l.list, x, y)) return null;
        for (l.row_y[0..entries.len], 0..) |row_y, row| {
            if (y >= row_y and y < row_y + l.row_h) return row;
        }
        return null;
    }

    /// Set the scroll, and keep the selection on a row that shows, so Return
    /// never opens one that is out of sight.
    fn scrollTo(self: *HiddenSwitcherComponent, host: *const types.UiHost, entries: []const usize, offset: f32) void {
        const l = computeLayout(host, entries, offset);
        self.scroll = l.metrics.offset;
        if (entries.len == 0) return;
        var sel = @min(self.selected, entries.len - 1);
        while (sel + 1 < entries.len and l.row_y[sel] < l.list.y) sel += 1;
        while (sel > 0 and l.row_y[sel] + l.row_h > l.list.y + l.list.h) sel -= 1;
        self.selected = sel;
    }

    /// Scroll just enough to show row `row` whole, and its repo's heading with it.
    fn scrollToRow(self: *HiddenSwitcherComponent, host: *const types.UiHost, entries: []const usize, row: usize) void {
        const l = computeLayout(host, entries, self.scroll);
        const bottom = l.row_y[row] + l.row_h;
        const top = if (row == 0)
            l.list.y - @as(c_int, @intFromFloat(@round(l.metrics.offset)))
        else if (startsGroup(host.sessions, entries, row))
            l.row_y[row - 1] + l.row_h
        else
            l.row_y[row];
        self.scroll = l.metrics.offset;
        if (top < l.list.y) {
            self.scroll -= @floatFromInt(l.list.y - top);
        } else if (bottom > l.list.y + l.list.h) {
            self.scroll += @floatFromInt(bottom - l.list.y - l.list.h);
        }
    }

    fn handleEvent(ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, out: *types.UiActionQueue) bool {
        const self: *HiddenSwitcherComponent = @ptrCast(@alignCast(ptr));

        // While open, typed characters drive the filter (KEY_DOWN for those keys is
        // swallowed below, so nothing leaks to the focused terminal).
        if (event.type == c.SDL_EVENT_TEXT_INPUT) {
            if (!self.open) return false;
            self.appendQuery(std.mem.span(event.text.text));
            return true;
        }

        // While open, the modal owns the mouse: hovering a row selects it, clicking
        // reveals it, clicking outside dismisses, and everything is swallowed so no
        // click/scroll leaks to the grid behind the dim.
        switch (event.type) {
            c.SDL_EVENT_MOUSE_MOTION => {
                if (!self.open) return false;
                var buf: [max_entries]usize = undefined;
                const n = collectHidden(host.sessions, self.query(), &buf);
                const mx: c_int = @intFromFloat(event.motion.x);
                const my: c_int = @intFromFloat(event.motion.y);
                const l = computeLayout(host, buf[0..n], self.scroll);
                if (self.bar.dragging) {
                    if (l.bar) |bar| self.scrollTo(host, buf[0..n], scrollbar.offsetForDrag(&self.bar, bar, l.metrics, my));
                    return true;
                }
                const over_bar = if (l.bar) |bar| scrollbar.hitTest(bar, mx, my) != .none else false;
                self.bar.setHovered(over_bar, host.now_ms);
                if (over_bar) return true;
                if (rowAt(l, buf[0..n], mx, my)) |row| self.selected = row;
                return true;
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                if (!self.open) return false;
                var buf: [max_entries]usize = undefined;
                const n = collectHidden(host.sessions, self.query(), &buf);
                const step: f32 = @floatFromInt(dpi.scale(scroll_speed, host.ui_scale));
                const before = computeLayout(host, buf[0..n], self.scroll);
                self.scrollTo(host, buf[0..n], before.metrics.offset - event.wheel.y * step);
                // The row now under the pointer is the selected one, as when hovering.
                if (host.mouse_has_position) {
                    const l = computeLayout(host, buf[0..n], self.scroll);
                    if (rowAt(l, buf[0..n], host.mouse_x, host.mouse_y)) |row| self.selected = row;
                }
                return true;
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (!self.open) return false;
                const mx: c_int = @intFromFloat(event.button.x);
                const my: c_int = @intFromFloat(event.button.y);
                var buf: [max_entries]usize = undefined;
                const n = collectHidden(host.sessions, self.query(), &buf);
                const l = computeLayout(host, buf[0..n], self.scroll);
                if (l.bar) |bar| {
                    const hit = scrollbar.hitTest(bar, mx, my);
                    if (hit == .track) self.scrollTo(host, buf[0..n], scrollbar.offsetForTrackClick(bar, l.metrics, my));
                    if (hit == .thumb) self.bar.beginDrag(bar, my, host.now_ms);
                    if (hit != .none) return true;
                }
                if (rowAt(l, buf[0..n], mx, my)) |row| {
                    if (geom.containsPoint(closeRect(l, row), mx, my)) {
                        // Stay open so several can be closed in a row; render
                        // auto-dismisses once nothing is hidden.
                        out.append(.{ .CloseHiddenTerminal = buf[row] }) catch |err| {
                            log.warn("failed to queue close action: {}", .{err});
                        };
                        return true;
                    }
                    out.append(.{ .RevealHiddenTerminal = buf[row] }) catch |err| {
                        log.warn("failed to queue reveal action: {}", .{err});
                    };
                    self.close();
                } else if (!geom.containsPoint(l.modal, mx, my)) {
                    self.close(); // click on the dim backdrop dismisses
                }
                return true;
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => {
                self.bar.endDrag(host.now_ms);
                return self.open;
            },
            else => {},
        }

        if (event.type != c.SDL_EVENT_KEY_DOWN) return false;

        const key = event.key.key;
        const mod = event.key.mod;
        const has_gui = (mod & c.SDL_KMOD_GUI) != 0;
        const has_blocking = (mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT)) != 0;
        const has_shift = (mod & c.SDL_KMOD_SHIFT) != 0;

        // Cmd+Shift+J toggles the switcher. When nothing is hidden we DON'T consume
        // it, so runtime's handler shows the "No hidden terminals" toast.
        if (has_gui and !has_blocking and has_shift and key == c.SDLK_J) {
            if (self.open) {
                self.close();
                return true;
            }
            var buf: [max_entries]usize = undefined;
            if (collectHidden(host.sessions, "", &buf) == 0) return false;
            self.openMenu();
            return true;
        }

        if (!self.open) return false;

        var buf: [max_entries]usize = undefined;
        const n = collectHidden(host.sessions, self.query(), &buf);
        const sel = if (n == 0) 0 else @min(self.selected, n - 1);

        switch (key) {
            c.SDLK_ESCAPE => self.close(),
            c.SDLK_BACKSPACE => self.backspaceQuery(),
            c.SDLK_UP => if (n > 0) {
                self.selected = if (sel == 0) n - 1 else sel - 1;
                self.scrollToRow(host, buf[0..n], self.selected);
            },
            c.SDLK_DOWN => if (n > 0) {
                self.selected = if (sel + 1 >= n) 0 else sel + 1;
                self.scrollToRow(host, buf[0..n], self.selected);
            },
            c.SDLK_RETURN, c.SDLK_KP_ENTER => if (n > 0) {
                out.append(.{ .RevealHiddenTerminal = buf[sel] }) catch |err| {
                    log.warn("failed to queue reveal action: {}", .{err});
                };
                self.close();
            },
            else => {}, // swallow other keys to stay modal
        }
        return true;
    }

    /// The word shown for each status (kept marker-free for testability).
    /// Claude hook states win; an idle session shows "hosting" when its
    /// process tree serves a local port, "idle" when Claude ran here before,
    /// and a plain dash when nothing has ever happened.
    fn statusLabel(info: types.SessionUiInfo) []const u8 {
        return switch (info.session_status) {
            .awaiting_approval => "needs you",
            .running => "working",
            .done => "done",
            .idle => if (info.hosting) "hosting" else if (info.claude_seen) "idle" else "\u{2013}", // –
        };
    }

    /// Leading dot: filled = attention/terminal, hollow = in progress/hosting,
    /// mid-dot = idle, none = never-touched dash rows.
    fn statusMarker(info: types.SessionUiInfo) []const u8 {
        return switch (info.session_status) {
            .awaiting_approval => "\u{25CF}", // ●
            .running => "\u{25CB}", // ○
            .done => "\u{25CF}", // ●
            .idle => if (info.hosting) "\u{25CB}" else if (info.claude_seen) "\u{00B7}" else "", // ○ / · / none
        };
    }

    fn statusColor(theme: *const colors.Theme, info: types.SessionUiInfo) c.SDL_Color {
        return switch (info.session_status) {
            .awaiting_approval => theme.palette[3], // yellow
            .running => theme.accent,
            .done => theme.palette[2], // green
            .idle => if (info.hosting) theme.palette[4] else theme.foreground, // blue when hosting
        };
    }

    /// Repo headings are orange like Cadre Dispatch's (its `--heading`): pale on
    /// a dark menu, deep on a light one. Not the palette's yellow, which this
    /// menu already uses for "needs you". The light value is deeper than
    /// Dispatch's because this panel is gray where Dispatch's is white.
    fn headingColor(theme: *const colors.Theme) c.SDL_Color {
        return if (theme.isLight())
            .{ .r = 0x8A, .g = 0x4B, .b = 0x00, .a = 255 }
        else
            .{ .r = 0xFF, .g = 0xCE, .b = 0x8A, .a = 255 };
    }

    fn render(ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *HiddenSwitcherComponent = @ptrCast(@alignCast(ptr));
        defer self.first_frame.markDrawn();
        if (!self.open) return;

        var buf: [max_entries]usize = undefined;
        const n = collectHidden(host.sessions, self.query(), &buf);
        // Unfiltered count for the title. Equals n with no filter, else a cheap
        // count rather than a second index-collecting scan.
        const total = if (self.query_len == 0) n else types.hiddenCount(host.sessions);
        if (total == 0) {
            // Nothing is hidden anymore (e.g. revealed elsewhere); dismiss.
            self.close();
            return;
        }
        const sel = if (n == 0) 0 else @min(self.selected, n - 1);
        const font_cache = assets.font_cache orelse return;
        const theme = host.theme;
        const ui_scale = host.ui_scale;

        const l = computeLayout(host, buf[0..n], self.scroll);
        const modal = l.modal;
        const modal_x = modal.x;
        const modal_y = modal.y;
        const modal_w = modal.w;
        const pad = l.pad;
        const gap = l.gap;
        const title_h = l.title_h;
        const search_h = l.search_h;
        const row_h = l.row_h;
        const radius = l.radius;

        // Dim the scene behind the modal.
        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        const scrim_tint = theme.scrim(120);
        _ = c.SDL_SetRenderDrawColor(renderer, scrim_tint.r, scrim_tint.g, scrim_tint.b, scrim_tint.a);
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(host.window_w),
            .h = @floatFromInt(host.window_h),
        });

        const panel_fill = theme.surface(2);
        _ = c.SDL_SetRenderDrawColor(renderer, panel_fill.r, panel_fill.g, panel_fill.b, 245);
        primitives.fillRoundedRect(renderer, modal, radius);
        _ = c.SDL_SetRenderDrawColor(renderer, theme.accent.r, theme.accent.g, theme.accent.b, 230);
        primitives.drawRoundedBorder(renderer, modal, radius);

        const title_fonts = font_cache.get(dpi.scale(18, ui_scale)) catch return;
        var title_buf: [48]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, "Hidden terminals ({d})", .{total}) catch |err| blk: {
            log.warn("title format failed: {}", .{err});
            break :blk "Hidden terminals";
        };
        drawText(self.allocator, renderer, title_fonts.regular, title, theme.foreground, modal_x + pad, modal_y + pad + @divFloor(title_h, 2));

        // Search bar (matches the recent-folders overlay style).
        const search_rect = geom.Rect{
            .x = modal_x + pad,
            .y = modal_y + pad + title_h + gap,
            .w = modal_w - 2 * pad,
            .h = search_h,
        };
        search_utils.renderSearchBar(
            self.allocator,
            renderer,
            host,
            search_rect,
            font_cache,
            self.query(),
            n,
            if (n > 0) sel else null,
        ) catch |err| log.warn("failed to render search bar: {}", .{err});

        const row_fonts = font_cache.get(dpi.scale(16, ui_scale)) catch return;
        const heading_fonts = font_cache.get(dpi.scale(13, ui_scale)) catch return;

        if (n == 0) {
            drawText(self.allocator, renderer, row_fonts.regular, "No matches", theme.foreground, modal_x + pad + gap, l.list.y + @divFloor(row_h, 2));
            return;
        }

        // Names stop short of the status column instead of running under it.
        const status_right = modal_x + modal_w - pad - l.close_w - gap;
        const name_clip = c.SDL_Rect{ .x = l.name_x, .y = l.list.y, .w = status_right - dpi.scale(112, ui_scale) - l.name_x, .h = l.list.h };
        // Rows scrolled partly out are cut at the list's edge.
        const list_clip = c.SDL_Rect{ .x = l.list.x, .y = l.list.y, .w = l.list.w, .h = l.list.h };
        _ = c.SDL_SetRenderClipRect(renderer, &list_clip);
        defer _ = c.SDL_SetRenderClipRect(renderer, null);

        for (0..n) |i| {
            const info = host.sessions[buf[i]];
            const row_y = l.row_y[i];
            const row_center = row_y + @divFloor(row_h, 2);
            // Out of view, its heading (just above it) included.
            if (row_y + row_h <= l.list.y or row_y - dpi.scale(30, ui_scale) >= l.list.y + l.list.h) continue;

            // The repo's name, small and orange, sitting just above its first row.
            if (startsGroup(host.sessions, buf[0..n], i)) {
                drawText(self.allocator, renderer, heading_fonts.regular, basenameOf(info), headingColor(theme), modal_x + pad, row_y - dpi.scale(11, ui_scale));
            }

            if (i == sel) {
                const hl = geom.Rect{ .x = modal_x + gap, .y = row_y, .w = modal_w - gap - (if (l.bar == null) gap else pad), .h = row_h };
                _ = c.SDL_SetRenderDrawColor(renderer, theme.accent.r, theme.accent.g, theme.accent.b, 60);
                primitives.fillRoundedRect(renderer, hl, dpi.scale(6, ui_scale));
            }

            _ = c.SDL_SetRenderClipRect(renderer, &name_clip);
            drawText(self.allocator, renderer, row_fonts.regular, rowName(info), theme.foreground, l.name_x, row_center);
            _ = c.SDL_SetRenderClipRect(renderer, &list_clip);

            var label_buf: [48]u8 = undefined;
            const marker = statusMarker(info);
            const label = if (marker.len == 0) statusLabel(info) else std.fmt.bufPrint(&label_buf, "{s} {s}", .{ marker, statusLabel(info) }) catch |err| blk: {
                log.warn("label format failed: {}", .{err});
                break :blk statusLabel(info);
            };
            drawTextRight(self.allocator, renderer, row_fonts.regular, label, statusColor(theme, info), status_right, row_center);

            if (i == sel) {
                const xr = closeRect(l, i);
                const over_x = host.mouse_has_position and geom.containsPoint(xr, host.mouse_x, host.mouse_y);
                if (over_x) {
                    _ = c.SDL_SetRenderDrawColor(renderer, theme.foreground.r, theme.foreground.g, theme.foreground.b, 40);
                    primitives.fillRoundedRect(renderer, xr, dpi.scale(5, ui_scale));
                }
                const x_color = if (over_x) theme.palette[1] else theme.foreground; // red on hover
                drawTextCentered(self.allocator, renderer, row_fonts.regular, "\u{00D7}", x_color, xr.x + @divFloor(xr.w, 2), row_center);
            }
        }

        // Stays up while there is more to see: it is what says the list goes on.
        if (l.bar) |bar| {
            self.bar.noteActivity(host.now_ms);
            self.bar.update(host.now_ms);
            scrollbar.render(renderer, bar, theme, &self.bar);
            self.bar.markDrawn();
        } else self.bar.hideNow();
    }

    /// Modal: covers the whole window while open, so the composer's native box
    /// (which AppKit draws above every SDL overlay) hides instead of showing
    /// through the menu (UiRoot.hitTestAbove).
    fn hitTest(ptr: *anyopaque, _: *const types.UiHost, _: c_int, _: c_int) bool {
        const self: *HiddenSwitcherComponent = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn wantsFrame(ptr: *anyopaque, host: *const types.UiHost) bool {
        _ = host;
        const self: *HiddenSwitcherComponent = @ptrCast(@alignCast(ptr));
        return self.open or self.first_frame.wantsFrame();
    }
};

/// Build a one-shot texture for `text` and blit it left-aligned at x, vertically
/// centered on center_y.
/// ponytail: rebuilt every frame the modal is open; it's a short list shown
/// briefly, so a glyph-texture cache isn't worth it yet.
fn drawText(allocator: std.mem.Allocator, renderer: *c.SDL_Renderer, font: *c.TTF_Font, text: []const u8, color: c.SDL_Color, x: c_int, center_y: c_int) void {
    if (text.len == 0) return;
    const tex = search_utils.makeTextTexture(allocator, renderer, font, text, color) catch return;
    defer c.SDL_DestroyTexture(tex.tex);
    _ = c.SDL_RenderTexture(renderer, tex.tex, null, &c.SDL_FRect{
        .x = @floatFromInt(x),
        .y = @floatFromInt(center_y - @divFloor(tex.h, 2)),
        .w = @floatFromInt(tex.w),
        .h = @floatFromInt(tex.h),
    });
}

/// Same as drawText but centered on `center_x`.
fn drawTextCentered(allocator: std.mem.Allocator, renderer: *c.SDL_Renderer, font: *c.TTF_Font, text: []const u8, color: c.SDL_Color, center_x: c_int, center_y: c_int) void {
    if (text.len == 0) return;
    const tex = search_utils.makeTextTexture(allocator, renderer, font, text, color) catch return;
    defer c.SDL_DestroyTexture(tex.tex);
    _ = c.SDL_RenderTexture(renderer, tex.tex, null, &c.SDL_FRect{
        .x = @floatFromInt(center_x - @divFloor(tex.w, 2)),
        .y = @floatFromInt(center_y - @divFloor(tex.h, 2)),
        .w = @floatFromInt(tex.w),
        .h = @floatFromInt(tex.h),
    });
}

/// Same as drawText but right-aligned to `right_x`.
fn drawTextRight(allocator: std.mem.Allocator, renderer: *c.SDL_Renderer, font: *c.TTF_Font, text: []const u8, color: c.SDL_Color, right_x: c_int, center_y: c_int) void {
    if (text.len == 0) return;
    const tex = search_utils.makeTextTexture(allocator, renderer, font, text, color) catch return;
    defer c.SDL_DestroyTexture(tex.tex);
    _ = c.SDL_RenderTexture(renderer, tex.tex, null, &c.SDL_FRect{
        .x = @floatFromInt(right_x - tex.w),
        .y = @floatFromInt(center_y - @divFloor(tex.h, 2)),
        .w = @floatFromInt(tex.w),
        .h = @floatFromInt(tex.h),
    });
}

// --- Tests ---

const test_sessions = [_]types.SessionUiInfo{
    .{ .dead = false, .spawned = true, .hidden = false, .cwd_basename = "visible" }, // 0
    .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "cadre", .agent_name = "claude" }, // 1
    .{ .dead = false, .spawned = false, .hidden = true, .cwd_basename = "dead" }, // 2: not spawned
    .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "cacha" }, // 3: no agent
};

fn testHost(sessions: []const types.SessionUiInfo, theme: *const colors.Theme) types.UiHost {
    return .{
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
        .sessions = sessions,
        .theme = theme,
    };
}

test "open switcher covers the window, so the composer hides under it" {
    var switcher = HiddenSwitcherComponent{ .allocator = std.testing.allocator };
    const host: types.UiHost = undefined;
    try std.testing.expect(!HiddenSwitcherComponent.hitTest(&switcher, &host, 10, 10));
    switcher.toggle();
    try std.testing.expect(HiddenSwitcherComponent.hitTest(&switcher, &host, 10, 10));
}

test "collectHidden picks only spawned+hidden, sorted by repo" {
    var buf: [max_entries]usize = undefined;
    const n = HiddenSwitcherComponent.collectHidden(&test_sessions, "", &buf);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(usize, 3), buf[0]); // cacha
    try std.testing.expectEqual(@as(usize, 1), buf[1]); // cadre
}

test "hidden terminals are grouped by repo, then by name, with a heading per repo" {
    const sessions = [_]types.SessionUiInfo{
        .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "kimoyo", .agent_name = "holdco" }, // 0
        .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "cadre", .agent_name = "dev" }, // 1
        .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "kimoyo", .agent_name = "Analyst" }, // 2
        .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "kimoyo" }, // 3: no agent
        .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = "Cacha", .agent_name = "jev" }, // 4
    };
    var buf: [max_entries]usize = undefined;
    const n = HiddenSwitcherComponent.collectHidden(&sessions, "", &buf);
    // Cacha/jev, cadre/dev, then kimoyo's three by name, case aside.
    try std.testing.expectEqualSlices(usize, &.{ 4, 1, 2, 0, 3 }, buf[0..n]);
    const heads = [_]bool{ true, true, true, false, false };
    for (heads, 0..) |head, i| try std.testing.expectEqual(head, HiddenSwitcherComponent.startsGroup(&sessions, buf[0..n], i));

    // A heading takes room above its repo's first row and is not itself a row.
    const theme = colors.Theme.default();
    const host = testHost(&sessions, &theme);
    const l = HiddenSwitcherComponent.computeLayout(&host, buf[0..n], 0);
    try std.testing.expect(l.row_y[0] > l.list.y);
    try std.testing.expect(l.row_y[1] > l.row_y[0] + l.row_h);
    try std.testing.expectEqual(l.row_y[2] + l.row_h, l.row_y[3]); // same repo: rows touch
    try std.testing.expectEqual(l.row_y[4] + l.row_h + l.pad, l.modal.y + l.modal.h);
    const x = l.modal.x + l.pad;
    try std.testing.expectEqual(@as(?usize, 1), HiddenSwitcherComponent.rowAt(l, buf[0..n], x, l.row_y[1] + 1));
    try std.testing.expectEqual(@as(?usize, null), HiddenSwitcherComponent.rowAt(l, buf[0..n], x, l.row_y[1] - 1));

    // Filtering drops a repo's heading with its rows.
    const m = HiddenSwitcherComponent.collectHidden(&sessions, "kimoyo", &buf);
    try std.testing.expectEqualSlices(usize, &.{ 2, 0, 3 }, buf[0..m]);
}

test "collectHidden filters by folder, case-insensitive" {
    var buf: [max_entries]usize = undefined;
    const n = HiddenSwitcherComponent.collectHidden(&test_sessions, "CAD", &buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 1), buf[0]);

    try std.testing.expectEqual(@as(usize, 0), HiddenSwitcherComponent.collectHidden(&test_sessions, "zzz", &buf));
}

test "collectHidden filters by agent name too" {
    var buf: [max_entries]usize = undefined;
    const n = HiddenSwitcherComponent.collectHidden(&test_sessions, "claude", &buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 1), buf[0]); // cadre runs claude
}

test "rowName is the agent's name, or shell without one" {
    try std.testing.expectEqualStrings("claude", HiddenSwitcherComponent.rowName(test_sessions[1]));
    try std.testing.expectEqualStrings("shell", HiddenSwitcherComponent.rowName(test_sessions[3]));
}

test "collectHidden returns 0 when nothing is hidden" {
    const sessions = [_]types.SessionUiInfo{
        .{ .dead = false, .spawned = true, .hidden = false },
        .{ .dead = false, .spawned = false, .hidden = false },
    };
    var buf: [max_entries]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), HiddenSwitcherComponent.collectHidden(&sessions, "", &buf));
}

test "statusLabel covers every status" {
    const base = types.SessionUiInfo{ .dead = false, .spawned = true, .hidden = true };

    var info = base;
    info.session_status = .awaiting_approval;
    try std.testing.expectEqualStrings("needs you", HiddenSwitcherComponent.statusLabel(info));
    info.session_status = .running;
    try std.testing.expectEqualStrings("working", HiddenSwitcherComponent.statusLabel(info));
    info.session_status = .done;
    try std.testing.expectEqualStrings("done", HiddenSwitcherComponent.statusLabel(info));
    info.session_status = .idle;
    try std.testing.expectEqualStrings("\u{2013}", HiddenSwitcherComponent.statusLabel(info));
    info.claude_seen = true;
    try std.testing.expectEqualStrings("idle", HiddenSwitcherComponent.statusLabel(info));
}

test "hosting shows only when no Claude state is active" {
    var info = types.SessionUiInfo{ .dead = false, .spawned = true, .hidden = true, .hosting = true };

    info.session_status = .idle;
    try std.testing.expectEqualStrings("hosting", HiddenSwitcherComponent.statusLabel(info));
    // Claude states take precedence over hosting.
    info.session_status = .running;
    try std.testing.expectEqualStrings("working", HiddenSwitcherComponent.statusLabel(info));
    info.session_status = .done;
    try std.testing.expectEqualStrings("done", HiddenSwitcherComponent.statusLabel(info));
    info.session_status = .awaiting_approval;
    try std.testing.expectEqualStrings("needs you", HiddenSwitcherComponent.statusLabel(info));
}

test "never-touched idle rows have no marker" {
    var info = types.SessionUiInfo{ .dead = false, .spawned = true, .hidden = true };
    info.session_status = .idle;
    try std.testing.expectEqualStrings("", HiddenSwitcherComponent.statusMarker(info));
    info.hosting = true;
    try std.testing.expectEqualStrings("\u{25CB}", HiddenSwitcherComponent.statusMarker(info));
}

test "backspaceQuery removes a whole UTF-8 codepoint" {
    var sw = HiddenSwitcherComponent{ .allocator = std.testing.allocator };
    sw.appendQuery("a\u{00E9}"); // 'a' + 'é' (2 bytes)
    try std.testing.expectEqual(@as(usize, 3), sw.query_len);
    sw.backspaceQuery();
    try std.testing.expectEqualStrings("a", sw.query());
    sw.backspaceQuery();
    try std.testing.expectEqual(@as(usize, 0), sw.query_len);
    sw.backspaceQuery(); // no-op on empty
    try std.testing.expectEqual(@as(usize, 0), sw.query_len);
}

test "closeRect sits inside its row at the right edge" {
    const theme = colors.Theme.default();
    const host = testHost(&test_sessions, &theme);
    var buf: [max_entries]usize = undefined;
    const entries = buf[0..HiddenSwitcherComponent.collectHidden(&test_sessions, "", &buf)];
    const l = HiddenSwitcherComponent.computeLayout(&host, entries, 0);
    const r1 = HiddenSwitcherComponent.closeRect(l, 1);
    const row1_y = l.row_y[1];
    try std.testing.expect(r1.y >= row1_y and r1.y + r1.h <= row1_y + l.row_h);
    try std.testing.expectEqual(l.modal.x + l.modal.w - l.pad, r1.x + r1.w);
    // The X's center is a row hit AND a close hit; the row's left edge is a row hit only.
    const cx = r1.x + @divFloor(r1.w, 2);
    const cy = r1.y + @divFloor(r1.h, 2);
    try std.testing.expectEqual(@as(?usize, 1), HiddenSwitcherComponent.rowAt(l, entries, cx, cy));
    try std.testing.expect(geom.containsPoint(r1, cx, cy));
    try std.testing.expect(!geom.containsPoint(r1, l.modal.x + l.pad, cy));
}

test "a list taller than the window stays on screen and scrolls to every row" {
    var sessions: [40]types.SessionUiInfo = undefined;
    const repos = [_][]const u8{ "cacha", "cadre", "kimoyo", "tecla" };
    for (&sessions, 0..) |*info, i| info.* = .{ .dead = false, .spawned = true, .hidden = true, .cwd_basename = repos[i / 10] };
    const theme = colors.Theme.default();
    var host = testHost(&sessions, &theme);
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();
    var sw = HiddenSwitcherComponent{ .allocator = std.testing.allocator };
    sw.toggle();

    var buf: [max_entries]usize = undefined;
    const entries = buf[0..HiddenSwitcherComponent.collectHidden(&sessions, "", &buf)];
    const shown = struct {
        fn f(l: HiddenSwitcherComponent.Layout, row: usize) bool {
            return l.row_y[row] >= l.list.y and l.row_y[row] + l.row_h <= l.list.y + l.list.h;
        }
    }.f;
    const top = HiddenSwitcherComponent.computeLayout(&host, entries, sw.scroll);
    try std.testing.expect(top.modal.y > 0 and top.modal.y + top.modal.h < host.window_h);
    try std.testing.expect(top.bar != null);
    try std.testing.expect(shown(top, 0) and !shown(top, 39));
    // A row below the fold can't be clicked through the modal's edge.
    const x = top.modal.x + top.pad;
    try std.testing.expectEqual(@as(?usize, null), HiddenSwitcherComponent.rowAt(top, entries, x, top.row_y[39] + 1));

    // Down shows each row in turn, then wraps to the top with its heading.
    var key = std.mem.zeroes(c.SDL_Event);
    key.type = c.SDL_EVENT_KEY_DOWN;
    key.key.key = c.SDLK_DOWN;
    for (1..40) |row| {
        try std.testing.expect(HiddenSwitcherComponent.handleEvent(&sw, &host, &key, &actions));
        try std.testing.expectEqual(row, sw.selected);
        try std.testing.expect(shown(HiddenSwitcherComponent.computeLayout(&host, entries, sw.scroll), row));
    }
    _ = HiddenSwitcherComponent.handleEvent(&sw, &host, &key, &actions);
    try std.testing.expectEqual(@as(f32, 0), sw.scroll);

    // The wheel reaches the last row, stops there, and selects what is under the pointer.
    host.mouse_has_position = true;
    host.mouse_x = x;
    host.mouse_y = top.list.y + top.list.h - 2;
    var wheel = std.mem.zeroes(c.SDL_Event);
    wheel.type = c.SDL_EVENT_MOUSE_WHEEL;
    wheel.wheel.y = -500;
    _ = HiddenSwitcherComponent.handleEvent(&sw, &host, &wheel, &actions);
    try std.testing.expect(shown(HiddenSwitcherComponent.computeLayout(&host, entries, sw.scroll), 39));
    try std.testing.expectEqual(@as(usize, 39), sw.selected);

    // With the pointer off the list, the selection still stays on a row that shows.
    host.mouse_x = 0;
    wheel.wheel.y = 5;
    _ = HiddenSwitcherComponent.handleEvent(&sw, &host, &wheel, &actions);
    try std.testing.expect(sw.selected < 39);
    try std.testing.expect(shown(HiddenSwitcherComponent.computeLayout(&host, entries, sw.scroll), sw.selected));

    // The bar's thumb drags the list back to the top.
    const low = HiddenSwitcherComponent.computeLayout(&host, entries, sw.scroll).bar.?.thumb_rect;
    var press = std.mem.zeroes(c.SDL_Event);
    press.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    press.button.x = @floatFromInt(low.x + 2);
    press.button.y = @floatFromInt(low.y + 2);
    _ = HiddenSwitcherComponent.handleEvent(&sw, &host, &press, &actions);
    var move = std.mem.zeroes(c.SDL_Event);
    move.type = c.SDL_EVENT_MOUSE_MOTION;
    _ = HiddenSwitcherComponent.handleEvent(&sw, &host, &move, &actions);
    try std.testing.expectEqual(@as(f32, 0), sw.scroll);
    try std.testing.expect(sw.open);
    press.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = HiddenSwitcherComponent.handleEvent(&sw, &host, &press, &actions);
    try std.testing.expect(!sw.bar.dragging);

    // Typing a filter starts from the top again.
    sw.appendQuery("tecla");
    try std.testing.expectEqual(@as(f32, 0), sw.scroll);
}
