const std = @import("std");
const c = @import("../c.zig");
const colors = @import("../colors.zig");
const ghostty_vt = @import("ghostty-vt");
const app_state = @import("../app/app_state.zig");
const grid_layout = @import("../app/grid_layout.zig");
const prompt_box = @import("../app/prompt_box.zig");
const geom = @import("../geom.zig");
const easing = @import("../anim/easing.zig");
const font_mod = @import("../font.zig");
const FontVariant = font_mod.Variant;
const name_bar = @import("name_bar.zig");
const pane_frame = @import("pane_frame.zig");
const Head = pane_frame.Head;
const session_state = @import("../session/state.zig");
const view_state = @import("../ui/session_view_state.zig");
const primitives = @import("../gfx/primitives.zig");
const dpi = @import("../dpi.zig");
const box_drawing = @import("../gfx/box_drawing.zig");
const session_interaction = @import("../ui/components/session_interaction.zig");
const scrollbar = @import("../ui/components/scrollbar.zig");
const ui_types = @import("../ui/types.zig");

const log = std.log.scoped(.render);

const SessionState = session_state.SessionState;
const SessionViewState = view_state.SessionViewState;
const Rect = geom.Rect;
const AnimationState = app_state.AnimationState;
const GridLayout = grid_layout.GridLayout;

/// Set once per frame at the top of render(); read by the overlay helpers so no
/// pane is drawn as the focused one while Cadre is in the background. Frame-scoped
/// render state, not persisted UI state.
var frame_window_focused: bool = true;
/// How much of the text shows while Cadre is in the background, and, while it
/// is in front, on every tile but the focused one.
const away_opacity: f32 = 0.6;
const unfocused_opacity: f32 = 0.55;
/// The name bars' tint, and a grey one's (a repo with one terminal showing).
const bar_tint: f32 = 0.21;
const bar_tint_grey: f32 = bar_tint * 0.6;
/// How far a tinted bar's text goes from the bar's colour toward white (dark theme).
const bar_text_lift: f32 = 0.35;
/// The box at a bar's right end that says "done" or "needs you" by its colour.
const status_box_pt: c_int = 44;
const needs_you_tint: f32 = 0.12;
const divider_opacity: f32 = 0.16;
const away_line_pt: c_int = 3;
const faint_factor: f32 = 0.6;
const cursor_color = c.SDL_Color{ .r = 215, .g = 186, .b = 125, .a = 255 };
/// Bright yellow (Claude Code's "auto mode" color): the line around the window
/// while Cadre is in the background. Darker on a light theme, to show at all.
const away_line_dark = c.SDL_Color{ .r = 249, .g = 217, .b = 73, .a = 255 };
const away_line_light = c.SDL_Color{ .r = 183, .g = 138, .b = 0, .a = 255 };
const dark_fallback = c.SDL_Color{ .r = 0, .g = 0, .b = 0, .a = 255 };

pub const RenderError = font_mod.Font.RenderGlyphError;

pub const RenderCache = struct {
    allocator: std.mem.Allocator,
    entries: []Entry,
    bar_fonts: name_bar.Fonts = .{},

    pub const CacheComposition = enum {
        content_only,
        content_and_overlays,
    };

    pub const CacheRenderMode = enum {
        full,
        grid,
    };

    pub const Entry = struct {
        texture: ?*c.SDL_Texture = null,
        width: c_int = 0,
        height: c_int = 0,
        cache_epoch: u64 = 0,
        presented_epoch: u64 = 0,
        cache_composition: CacheComposition = .content_only,
        cache_render_mode: CacheRenderMode = .full,
        label: name_bar.Label = .{},

        pub fn deinit(self: *Entry) void {
            if (self.texture) |tex| c.SDL_DestroyTexture(tex);
            self.label.deinit();
            self.* = .{};
        }
    };

    pub fn init(allocator: std.mem.Allocator, session_count: usize) !RenderCache {
        const entries = try allocator.alloc(Entry, session_count);
        for (entries) |*cache_entry| {
            cache_entry.* = .{};
        }
        return .{ .allocator = allocator, .entries = entries };
    }

    pub fn deinit(self: *RenderCache) void {
        for (self.entries) |*cache_entry| cache_entry.deinit();
        self.bar_fonts.deinit();
        self.allocator.free(self.entries);
        self.entries = &[_]Entry{};
    }

    pub fn entry(self: *RenderCache, idx: usize) *Entry {
        return &self.entries[idx];
    }

    pub fn anyDirty(self: *RenderCache, sessions: []const *SessionState) bool {
        std.debug.assert(sessions.len == self.entries.len);
        for (sessions, 0..) |session, i| {
            if (!session.isVisible()) continue;
            if (session.render_epoch != self.entries[i].presented_epoch) return true;
        }
        return false;
    }
};

pub fn render(
    renderer: *c.SDL_Renderer,
    render_cache: *RenderCache,
    sessions: []const *SessionState,
    views: []SessionViewState,
    /// Where every grid tile is.
    lines: *const grid_layout.GridLines,
    grid_cols: usize,
    grid_rows: usize,
    anim_state: *const AnimationState,
    current_time: i64,
    font: *font_mod.Font,
    /// Font opened at the grid's native cell size, rendered at grid_render_scale
    /// (~1.0) in settled Grid views so small text stays crisp.
    grid_font: *font_mod.Font,
    grid_render_scale: f32,
    term_cols: u16,
    term_rows: u16,
    window_width: c_int,
    window_height: c_int,
    theme: *const colors.Theme,
    ui_scale: f32,
    grid_font_scale: f32,
    grid: ?*const GridLayout,
    window_focused: bool,
    inactive_overlay_alpha: u8,
    /// The composer's box reaches this far above Claude's input box in one
    /// pane (full view, or a settled grid tile).
    prompt_lift: ?ui_types.PromptLift,
) RenderError!void {
    _ = c.SDL_SetRenderDrawColor(renderer, theme.background.r, theme.background.g, theme.background.b, 255);
    _ = c.SDL_RenderClear(renderer);
    std.debug.assert(sessions.len == views.len);
    // 0 turns the background look off altogether.
    frame_window_focused = window_focused or inactive_overlay_alpha == 0;
    render_cache.bar_fonts.use(dpi.scale(name_bar.text_pt, ui_scale));
    const bar_fonts = &render_cache.bar_fonts;
    const full_head = pane_frame.headOf(window_height, font.cell_height, ui_scale);
    const tileHead = struct {
        fn f(l: *const grid_layout.GridLines, i: usize, tile_font: *const font_mod.Font, scale: f32) Head {
            return pane_frame.headOf(l.tileRect(i).h, tile_font.cell_height, scale);
        }
    }.f;

    // Use the larger dimension for grid scale to ensure proper scaling
    // Multiply by grid_font_scale to allow proportionally larger font in grid view
    const grid_dim = @max(grid_cols, grid_rows);
    const base_grid_scale: f32 = 1.0 / @as(f32, @floatFromInt(grid_dim));
    const grid_scale: f32 = base_grid_scale * grid_font_scale;
    const grid_slots_to_render: usize = @min(sessions.len, grid_cols * grid_rows);

    switch (anim_state.mode) {
        .Grid => {
            // Two-pass rendering: non-waving sessions first, waving on top.
            // This prevents the horizontally-expanded strips from being occluded
            // by neighbours that render after the waving terminal in the Z order.
            var pass: u8 = 0;
            while (pass < 2) : (pass += 1) {
                var i: usize = 0;
                while (i < grid_slots_to_render) : (i += 1) {
                    const session = sessions[i];
                    if (!session.isVisible()) continue;

                    const view = &views[i];
                    const attn_waving = view.wave_start_time > 0 and
                        current_time >= view.wave_start_time and
                        (current_time - view.wave_start_time) < session_interaction.wave_total_ms;
                    const nav_waving = view.nav_wave_start_time > 0 and
                        current_time >= view.nav_wave_start_time and
                        (current_time - view.nav_wave_start_time) < session_interaction.nav_wave_total_ms;
                    const is_waving = attn_waving or nav_waving;

                    if (is_waving != (pass == 1)) continue;

                    const cell_rect = lines.tileRect(i);

                    const entry = render_cache.entry(i);
                    const session_dims = sessionTermDims(session, term_cols, term_rows);
                    try renderSessionCached(renderer, bar_fonts, session, view, entry, cell_rect, tileHead(lines, i, grid_font, ui_scale), grid_render_scale, i == anim_state.focused_session, true, currentWaveEffect(view, current_time), grid_font, session_dims.cols, session_dims.rows, current_time, true, theme, ui_scale);
                    if (prompt_lift) |lift| {
                        // A waving tile is drawn in strips; the lift waits the wave out.
                        if (lift.session == i and !is_waving and grid_render_scale == 1.0) {
                            if (entry.texture) |tex| liftPromptRows(renderer, tex, cell_rect, lift, grid_font, theme, ui_scale);
                        }
                    }
                }
            }
        },
        .Full => {
            releaseNonFocusedCaches(render_cache, anim_state.focused_session);
            const full_rect = Rect{ .x = 0, .y = 0, .w = window_width, .h = window_height };
            const entry = render_cache.entry(anim_state.focused_session);
            const focused_session = sessions[anim_state.focused_session];
            const focused_dims = sessionTermDims(focused_session, term_cols, term_rows);
            try renderSessionCached(renderer, bar_fonts, focused_session, &views[anim_state.focused_session], entry, full_rect, full_head, 1.0, true, true, null, font, focused_dims.cols, focused_dims.rows, current_time, false, theme, ui_scale);
            if (prompt_lift) |lift| {
                if (lift.session == anim_state.focused_session) {
                    if (entry.texture) |tex| liftPromptRows(renderer, tex, full_rect, lift, font, theme, ui_scale);
                }
            }
        },
        .PanningLeft, .PanningRight => {
            const elapsed = current_time - anim_state.start_time;
            const progress = @min(1.0, @as(f32, @floatFromInt(elapsed)) / @as(f32, app_state.animation_duration_ms));
            const eased = easing.easeInOutCubic(progress);

            const offset = @as(c_int, @intFromFloat(@as(f32, @floatFromInt(window_width)) * eased));
            const pan_offset = if (anim_state.mode == .PanningLeft) -offset else offset;

            const prev_rect = Rect{ .x = pan_offset, .y = 0, .w = window_width, .h = window_height };
            const prev_entry = render_cache.entry(anim_state.previous_session);
            const prev_session = sessions[anim_state.previous_session];
            const prev_dims = sessionTermDims(prev_session, term_cols, term_rows);
            try renderSession(renderer, bar_fonts, prev_session, &views[anim_state.previous_session], prev_entry, prev_rect, full_head, 1.0, false, font, prev_dims.cols, prev_dims.rows, current_time, false, theme, ui_scale);

            const new_offset = if (anim_state.mode == .PanningLeft)
                window_width - offset
            else
                -window_width + offset;
            const new_rect = Rect{ .x = new_offset, .y = 0, .w = window_width, .h = window_height };
            const new_entry = render_cache.entry(anim_state.focused_session);
            const new_session = sessions[anim_state.focused_session];
            const new_dims = sessionTermDims(new_session, term_cols, term_rows);
            try renderSession(renderer, bar_fonts, new_session, &views[anim_state.focused_session], new_entry, new_rect, full_head, 1.0, true, font, new_dims.cols, new_dims.rows, current_time, false, theme, ui_scale);
        },
        .PanningUp, .PanningDown => {
            const elapsed = current_time - anim_state.start_time;
            const progress = @min(1.0, @as(f32, @floatFromInt(elapsed)) / @as(f32, app_state.animation_duration_ms));
            const eased = easing.easeInOutCubic(progress);

            const offset = @as(c_int, @intFromFloat(@as(f32, @floatFromInt(window_height)) * eased));
            const pan_offset = if (anim_state.mode == .PanningUp) -offset else offset;

            const prev_rect = Rect{ .x = 0, .y = pan_offset, .w = window_width, .h = window_height };
            const prev_entry = render_cache.entry(anim_state.previous_session);
            const prev_session = sessions[anim_state.previous_session];
            const prev_dims = sessionTermDims(prev_session, term_cols, term_rows);
            try renderSession(renderer, bar_fonts, prev_session, &views[anim_state.previous_session], prev_entry, prev_rect, full_head, 1.0, false, font, prev_dims.cols, prev_dims.rows, current_time, false, theme, ui_scale);

            const new_offset = if (anim_state.mode == .PanningUp)
                window_height - offset
            else
                -window_height + offset;
            const new_rect = Rect{ .x = 0, .y = new_offset, .w = window_width, .h = window_height };
            const new_entry = render_cache.entry(anim_state.focused_session);
            const new_session = sessions[anim_state.focused_session];
            const new_dims = sessionTermDims(new_session, term_cols, term_rows);
            try renderSession(renderer, bar_fonts, new_session, &views[anim_state.focused_session], new_entry, new_rect, full_head, 1.0, true, font, new_dims.cols, new_dims.rows, current_time, false, theme, ui_scale);
        },
        .Expanding, .Collapsing => {
            const animating_rect = anim_state.getCurrentRect(current_time);
            const elapsed = current_time - anim_state.start_time;
            const progress = @min(1.0, @as(f32, @floatFromInt(elapsed)) / @as(f32, app_state.animation_duration_ms));
            const eased = easing.easeInOutCubic(progress);
            const anim_scale = if (anim_state.mode == .Expanding)
                grid_scale + (1.0 - grid_scale) * eased
            else
                1.0 - (1.0 - grid_scale) * eased;

            var i: usize = 0;
            while (i < grid_slots_to_render) : (i += 1) {
                const session = sessions[i];
                if (i != anim_state.focused_session) {
                    if (!session.isVisible()) continue;
                    const cell_rect = lines.tileRect(i);

                    const entry = render_cache.entry(i);
                    const session_dims = sessionTermDims(session, term_cols, term_rows);
                    try renderSessionCached(renderer, bar_fonts, session, &views[i], entry, cell_rect, tileHead(lines, i, grid_font, ui_scale), grid_scale, false, true, currentWaveEffect(&views[i], current_time), font, session_dims.cols, session_dims.rows, current_time, true, theme, ui_scale);
                }
            }

            const tile_head = tileHead(lines, anim_state.focused_session, grid_font, ui_scale);
            const head = if (anim_state.mode == .Expanding) Head.mix(tile_head, full_head, eased) else Head.mix(full_head, tile_head, eased);
            const entry = render_cache.entry(anim_state.focused_session);
            const focused_session = sessions[anim_state.focused_session];
            const focused_dims = sessionTermDims(focused_session, term_cols, term_rows);
            try renderSession(renderer, bar_fonts, focused_session, &views[anim_state.focused_session], entry, animating_rect, head, anim_scale, true, font, focused_dims.cols, focused_dims.rows, current_time, true, theme, ui_scale);
        },
        .GridResizing => {
            // Render session contents first so borders draw on top.
            for (sessions, 0..) |session, i| {
                if (!session.isVisible()) continue;

                // Get animated rect from GridLayout if available
                // Mid-slide rect from GridLayout; a new session (no animation) is at its final place.
                const cell_rect: Rect = if (grid) |g| g.getAnimatedRect(i, current_time) orelse lines.tileRect(i) else lines.tileRect(i);

                const entry = render_cache.entry(i);
                const session_dims = sessionTermDims(session, term_cols, term_rows);
                try renderSessionCached(renderer, bar_fonts, session, &views[i], entry, cell_rect, tileHead(lines, i, grid_font, ui_scale), grid_render_scale, i == anim_state.focused_session, false, currentWaveEffect(&views[i], current_time), grid_font, session_dims.cols, session_dims.rows, current_time, true, theme, ui_scale);
            }

            // Render borders and overlays on top of the animated content.
            for (sessions, 0..) |session, i| {
                if (!session.isVisible()) continue;

                // Mid-slide rect from GridLayout; a new session (no animation) is at its final place.
                const cell_rect: Rect = if (grid) |g| g.getAnimatedRect(i, current_time) orelse lines.tileRect(i) else lines.tileRect(i);

                renderSessionOverlays(renderer, bar_fonts, session, &views[i], render_cache.entry(i), cell_rect, tileHead(lines, i, grid_font, ui_scale), i == anim_state.focused_session, current_time, true, theme, ui_scale);
            }
        },
    }

    // App-focus indicator: a yellow line around the window when Cadre is not the
    // frontmost app (the panes' text is faded then, see renderSessionOverlays).
    // Drawn last and fresh every frame, so it tracks focus immediately;
    // inactive_overlay_alpha is its opacity.
    if (!frame_window_focused) {
        var color = if (theme.isLight()) away_line_light else away_line_dark;
        color.a = inactive_overlay_alpha;
        primitives.drawThickBorder(renderer, .{ .x = 0, .y = 0, .w = window_width, .h = window_height }, dpi.scale(away_line_pt, ui_scale), 0, color);
    }
}

/// The composer's box (ui/components/composer.zig) sits on Claude Code's input
/// box and reaches `lift.px` pixels above it, over the conversation's last
/// rows. Move that box's top rule and its prompt mark up to the grown box's
/// top, as the very pixels the terminal drew (`tex` is the pane's texture, laid
/// out like `rect`), and blank what the box now stands on. The native box
/// covers its own rect; this is the part of the terminal left around it.
/// ponytail: blanks with the theme's background, like the box; a program that
/// set its own (OSC 11) shows a seam.
fn liftPromptRows(renderer: *c.SDL_Renderer, tex: *c.SDL_Texture, rect: Rect, lift: ui_types.PromptLift, font: *const font_mod.Font, theme: *const colors.Theme, ui_scale: f32) void {
    const cell_h = font.cell_height;
    const local = Rect{ .x = 0, .y = 0, .w = rect.w, .h = rect.h };
    const content = pane_frame.contentOf(local, cell_h, ui_scale) orelse return;
    const left = content.x;
    const top = content.y;
    // A pane faded by the background look: the moved rows are drawn as faint.
    if (!frame_window_focused) _ = c.SDL_SetTextureAlphaMod(tex, unitAlpha(textOpacity(true, false, false)));
    defer _ = c.SDL_SetTextureAlphaMod(tex, 255);
    // The mark, and any image tokens the box starts right of.
    const gutter_w = (ui_types.prompt_gutter_cols + @as(c_int, lift.lead)) * font.cell_width;
    const content_w = content.w;
    const up = lift.px;
    // Texture-local tops of the rule's row and the input's first row.
    const rule_y = top + @as(c_int, lift.top_rule) * cell_h;
    const first_y = top + @as(c_int, lift.first) * cell_h;
    if (rule_y - up < top) return;

    _ = c.SDL_SetRenderDrawColor(renderer, theme.background.r, theme.background.g, theme.background.b, 255);
    const fill = struct {
        fn f(r: *c.SDL_Renderer, x: c_int, y: c_int, w: c_int, h: c_int) void {
            _ = c.SDL_RenderFillRect(r, &c.SDL_FRect{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(w), .h = @floatFromInt(h) });
        }
    }.f;
    const copyUp = struct {
        fn f(r: *c.SDL_Renderer, t: *c.SDL_Texture, dx: c_int, dy: c_int, x: c_int, y: c_int, w: c_int, h: c_int, by: c_int) void {
            const src = c.SDL_FRect{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(w), .h = @floatFromInt(h) };
            const dst = c.SDL_FRect{ .x = @floatFromInt(dx + x), .y = @floatFromInt(dy + y - by), .w = @floatFromInt(w), .h = @floatFromInt(h) };
            _ = c.SDL_RenderTexture(r, t, &src, &dst);
        }
    }.f;
    // From the rule's new row down to the input's first row, then the old mark.
    fill(renderer, rect.x + left, rect.y + rule_y - up, content_w, first_y - (rule_y - up));
    fill(renderer, rect.x + left, rect.y + first_y, gutter_w, cell_h);
    copyUp(renderer, tex, rect.x, rect.y, left, rule_y, content_w, cell_h, up);
    copyUp(renderer, tex, rect.x, rect.y, left, first_y, gutter_w, cell_h, up);

    // The box held above an input that dropped for a moment: what is under
    // the input comes up as far, over the rows the box has left.
    const drop = @as(c_int, lift.drop) * cell_h;
    const below_y = top + (@as(c_int, lift.last) + 1) * cell_h;
    const below_h = rect.h - below_y;
    if (drop > 0 and below_h > 0) {
        fill(renderer, rect.x + left, rect.y + below_y - drop, content_w, below_h + drop);
        copyUp(renderer, tex, rect.x, rect.y, left, below_y, content_w, below_h, drop);
    }
}

fn unitAlpha(opacity: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(opacity, 0, 1) * 255));
}

/// How strongly a pane's text shows. `stands_out`: focused, or waiting for you.
fn textOpacity(away: bool, is_grid_view: bool, stands_out: bool) f32 {
    // In the background no tile is the focused one: all fade alike.
    if (away) return away_opacity;
    return if (is_grid_view and !stands_out) unfocused_opacity else 1;
}

fn fillRect(renderer: *c.SDL_Renderer, rect: Rect, color: c.SDL_Color, opacity: f32) void {
    if (rect.w <= 0 or rect.h <= 0) return;
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    _ = c.SDL_SetRenderDrawColor(renderer, color.r, color.g, color.b, unitAlpha(opacity));
    _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.w),
        .h = @floatFromInt(rect.h),
    });
}

fn renderSession(
    renderer: *c.SDL_Renderer,
    bar_fonts: *const name_bar.Fonts,
    session: *SessionState,
    view: *SessionViewState,
    cache_entry: *RenderCache.Entry,
    rect: Rect,
    head: Head,
    scale: f32,
    is_focused: bool,
    font: *font_mod.Font,
    term_cols: u16,
    term_rows: u16,
    current_time_ms: i64,
    is_grid_view: bool,
    theme: *const colors.Theme,
    ui_scale: f32,
) RenderError!void {
    try renderSessionContent(renderer, session, view, rect, head, scale, is_focused, font, term_cols, term_rows, current_time_ms, is_grid_view, theme, ui_scale);
    renderSessionOverlays(renderer, bar_fonts, session, view, cache_entry, rect, head, is_focused, current_time_ms, is_grid_view, theme, ui_scale);
    cache_entry.presented_epoch = session.render_epoch;
}

fn renderSessionContent(
    renderer: *c.SDL_Renderer,
    session: *SessionState,
    view: *const SessionViewState,
    rect: Rect,
    head: Head,
    scale: f32,
    is_focused: bool,
    font: *font_mod.Font,
    term_cols: u16,
    term_rows: u16,
    _: i64,
    is_grid_view: bool,
    theme: *const colors.Theme,
    ui_scale: f32,
) RenderError!void {
    if (!session.isVisible()) return;

    const terminal = session.terminal orelse {
        log.err("session {d} is spawned but terminal is null!", .{session.id});
        return;
    };

    const base_bg = c.SDL_Color{ .r = theme.background.r, .g = theme.background.g, .b = theme.background.b, .a = 255 };
    const base_fg = c.SDL_Color{ .r = theme.foreground.r, .g = theme.foreground.g, .b = theme.foreground.b, .a = 255 };
    const session_bg_color = if (terminal.colors.background.get()) |rgb|
        c.SDL_Color{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = 255 }
    else
        base_bg;
    const session_fg_color = if (terminal.colors.foreground.get()) |rgb|
        c.SDL_Color{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = 255 }
    else
        base_fg;

    _ = c.SDL_SetRenderDrawColor(renderer, session_bg_color.r, session_bg_color.g, session_bg_color.b, session_bg_color.a);
    const bg_rect = c.SDL_FRect{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.w),
        .h = @floatFromInt(rect.h),
    };
    _ = c.SDL_RenderFillRect(renderer, &bg_rect);
    const screen = terminal.screens.active;
    const cursor_visible = terminal.modes.get(.cursor_visible);
    const cursor = screen.cursor;
    const cursor_col: usize = cursor.x;
    const cursor_row: usize = cursor.y;
    const should_render_cursor = !view.is_viewing_scrollback and is_focused and !session.dead and cursor_visible;
    const pages = screen.pages;

    const base_cell_width = font.cell_width;
    const base_cell_height = font.cell_height;

    const cell_width_actual: c_int = @max(1, @as(c_int, @intFromFloat(@as(f32, @floatFromInt(base_cell_width)) * scale)));
    const cell_height_actual: c_int = @max(1, @as(c_int, @intFromFloat(@as(f32, @floatFromInt(base_cell_height)) * scale)));

    const content = pane_frame.contentUnder(rect, head, ui_scale) orelse return;
    const drawable_w: c_int = content.w;
    const drawable_h: c_int = content.h;
    const origin_x: c_int = content.x;
    const origin_y: c_int = content.y;

    const max_cols_fit: usize = @intCast(@max(0, @divFloor(drawable_w, cell_width_actual)));
    const max_rows_fit: usize = @intCast(@max(0, @divFloor(drawable_h, cell_height_actual)));
    const visible_cols: usize = @min(@as(usize, term_cols), max_cols_fit);
    const visible_rows: usize = @min(@as(usize, term_rows), max_rows_fit);
    const active_row_offset = activeScreenRowOffset(term_rows, visible_rows, cursor_row, is_grid_view, view.is_viewing_scrollback);

    const active_selection = screen.selection;
    // The agent's name on Claude's input box is in the name bar already.
    const rule_label = if (view.is_viewing_scrollback) null else prompt_box.ruleLabel(&terminal);

    var row: usize = 0;
    while (row < visible_rows) : (row += 1) {
        const eff_cw = cell_width_actual;
        const eff_ch = cell_height_actual;

        // Buffer for a single shaped render run.
        // 512 codepoints comfortably exceeds typical terminal line widths,
        // avoids excessive splitting in normal use, and bounds per-run work.
        var run_buf: [512]u21 = undefined;
        var run_len: usize = 0;
        var run_cells: c_int = 0;
        var run_x: c_int = 0;
        var run_fg: c.SDL_Color = undefined;
        var run_fallback: font_mod.Fallback = .primary;
        var run_width_cells: c_int = 0;
        var run_variant: FontVariant = .regular;

        var underline_count: usize = 0;
        var underline_segments: [256]struct { x_start: f32, x_end: f32, y_pos: f32, color: c.SDL_Color } = undefined;

        var col: usize = 0;
        while (col < visible_cols) : (col += 1) {
            const source_row = row + active_row_offset;
            const on_label = if (rule_label) |label| label.covers(col, source_row) else false;
            const list_cell = pages.getCell(if (view.is_viewing_scrollback)
                .{ .viewport = .{ .x = @intCast(col), .y = @intCast(row) } }
            else
                .{ .active = .{ .x = if (on_label) 0 else @intCast(col), .y = @intCast(source_row) } }) orelse continue;

            const cell = list_cell.cell;
            const cp: u21 = if (cell.content_tag == .codepoint or cell.content_tag == .codepoint_grapheme) cell.content.codepoint else 0;
            const glyph_width_cells: c_int = switch (cell.wide) {
                .wide => 2,
                else => 1,
            };

            const x: c_int = origin_x + @as(c_int, @intCast(col)) * eff_cw;
            const y: c_int = origin_y + @as(c_int, @intCast(row)) * cell_height_actual;

            if (x + eff_cw <= rect.x or x >= rect.x + rect.w) continue;
            if (y + eff_ch <= rect.y or y >= rect.y + rect.h) continue;

            const on_cursor = should_render_cursor and cursor_col == col and cursor_row == source_row;

            const style = list_cell.style();
            var fg_color = getCellColor(style.fg_color, session_fg_color, &terminal.colors.palette.current);
            var bg_color = if (style.bg(list_cell.cell, &terminal.colors.palette.current)) |rgb|
                c.SDL_Color{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = 255 }
            else
                session_bg_color;
            const variant = chooseVariant(style);

            if (style.flags.inverse) {
                const tmp = fg_color;
                fg_color = bg_color;
                bg_color = tmp;
            }

            if (style.flags.faint) {
                fg_color = applyFaint(fg_color, bg_color);
            }

            if (on_cursor) {
                bg_color = cursor_color;
                fg_color = chooseCursorFg(theme);
            }

            // Selected text renders as black glyphs on a solid white background for
            // high contrast. Set here so the normal bg fill + glyph run pick it up;
            // the run flushes when fg changes, so the black text lands at the edges.
            const is_selected = blk: {
                const sel = active_selection orelse break :blk false;
                const point_tag = if (view.is_viewing_scrollback)
                    ghostty_vt.point.Point{ .viewport = .{ .x = @intCast(col), .y = @intCast(row) } }
                else
                    ghostty_vt.point.Point{ .active = .{ .x = @intCast(col), .y = @intCast(source_row) } };
                const pin = pages.pin(point_tag) orelse break :blk false;
                break :blk sel.contains(screen, pin);
            };
            if (is_selected) {
                bg_color = c.SDL_Color{ .r = 255, .g = 255, .b = 255, .a = 255 };
                fg_color = c.SDL_Color{ .r = 0, .g = 0, .b = 0, .a = 255 };
            }

            if (is_selected or !colors.colorsEqual(bg_color, session_bg_color)) {
                _ = c.SDL_SetRenderDrawColor(renderer, bg_color.r, bg_color.g, bg_color.b, 255);
                const cell_rect = c.SDL_FRect{
                    .x = @floatFromInt(x),
                    .y = @floatFromInt(y),
                    .w = @floatFromInt(eff_cw),
                    .h = @floatFromInt(eff_ch),
                };
                _ = c.SDL_RenderFillRect(renderer, &cell_rect);
            }

            const has_hover_underline = blk: {
                const link_start = view.hovered_link_start orelse break :blk false;
                const link_end = view.hovered_link_end orelse break :blk false;
                const point_for_link = if (view.is_viewing_scrollback)
                    ghostty_vt.point.Point{ .viewport = .{ .x = @intCast(col), .y = @intCast(row) } }
                else
                    ghostty_vt.point.Point{ .active = .{ .x = @intCast(col), .y = @intCast(source_row) } };
                const link_pin = pages.pin(point_for_link) orelse break :blk false;
                const link_sel = ghostty_vt.Selection.init(link_start, link_end, false);
                break :blk link_sel.contains(screen, link_pin);
            };

            if ((style.flags.underline != .none or has_hover_underline) and underline_count < underline_segments.len) {
                underline_segments[underline_count] = .{
                    .x_start = @floatFromInt(x),
                    .x_end = @floatFromInt(x + eff_cw * glyph_width_cells - 1),
                    .y_pos = @floatFromInt(y + eff_ch - 1),
                    .color = fg_color,
                };
                underline_count += 1;
            }

            const is_box_drawing = cp != 0 and cp != ' ' and !style.flags.invisible and box_drawing.render(renderer, cp, x, y, eff_cw, eff_ch, fg_color);
            if (is_box_drawing) {
                try flushRun(font, run_buf[0..], run_len, run_x, y, run_cells, eff_cw, eff_ch, run_fg, run_variant);
                run_len = 0;
                run_cells = 0;
                run_width_cells = 0;
                continue;
            }

            const is_fill_glyph = cp != 0 and cp != ' ' and !style.flags.invisible and isFullCellGlyph(cp);

            if (is_fill_glyph) {
                try flushRun(font, run_buf[0..], run_len, run_x, y, run_cells, eff_cw, eff_ch, run_fg, run_variant);
                run_len = 0;
                run_cells = 0;
                run_width_cells = 0;

                const draw_width = eff_cw * glyph_width_cells;
                try font.renderGlyphFill(cp, x, y, draw_width, eff_ch, fg_color, variant);
                continue;
            }

            if (cp != 0 and cp != ' ' and !style.flags.invisible) {
                var cluster_buf: [16]u21 = undefined;
                var cluster_len: usize = 0;
                cluster_buf[cluster_len] = cp;
                cluster_len += 1;

                if (cell.hasGrapheme()) {
                    if (list_cell.node.data.lookupGrapheme(list_cell.cell)) |extra| {
                        for (extra) |gcp| {
                            if (cluster_len >= cluster_buf.len) break;
                            cluster_buf[cluster_len] = gcp;
                            cluster_len += 1;
                        }
                    }
                }

                const fallback_choice = font.classifyFallback(cluster_buf[0..cluster_len]);

                if (run_len == 0) {
                    run_x = x;
                    run_fg = fg_color;
                    run_fallback = fallback_choice;
                    run_width_cells = glyph_width_cells;
                    run_variant = variant;
                }

                if (shouldFlushRun(
                    run_len,
                    run_buf.len,
                    cluster_len,
                    run_fg,
                    fg_color,
                    run_fallback,
                    fallback_choice,
                    run_width_cells,
                    glyph_width_cells,
                    run_cells,
                    eff_cw,
                    run_variant,
                    variant,
                )) {
                    try flushRun(font, run_buf[0..], run_len, run_x, y, run_cells, eff_cw, eff_ch, run_fg, run_variant);
                    run_x = x;
                    run_fg = fg_color;
                    run_fallback = fallback_choice;
                    run_len = 0;
                    run_cells = 0;
                    run_width_cells = glyph_width_cells;
                    run_variant = variant;
                }

                if (cluster_len > run_buf.len) {
                    const draw_width = eff_cw * glyph_width_cells;
                    try font.renderCluster(cluster_buf[0..cluster_len], x, y, draw_width, eff_ch, fg_color, variant);
                    run_len = 0;
                    run_cells = 0;
                    run_width_cells = 0;
                    continue;
                }

                @memcpy(run_buf[run_len .. run_len + cluster_len], cluster_buf[0..cluster_len]);
                run_len += cluster_len;
                run_cells += glyph_width_cells;
            } else {
                try flushRun(font, run_buf[0..], run_len, run_x, y, run_cells, eff_cw, eff_ch, run_fg, run_variant);
                run_len = 0;
                run_cells = 0;
                run_width_cells = 0;
            }
        }

        try flushRun(font, run_buf[0..], run_len, run_x, origin_y + @as(c_int, @intCast(row)) * cell_height_actual, run_cells, eff_cw, eff_ch, run_fg, run_variant);

        for (underline_segments[0..underline_count]) |seg| {
            _ = c.SDL_SetRenderDrawColor(renderer, seg.color.r, seg.color.g, seg.color.b, 255);
            _ = c.SDL_RenderLine(renderer, seg.x_start, seg.y_pos, seg.x_end, seg.y_pos);
        }
    }

    if (session.dead) {
        const message = "[Process completed]";
        const message_row: usize = @intCast(cursor.y);
        const visible_end_row = active_row_offset + visible_rows;

        if (message_row >= active_row_offset and message_row < visible_end_row) {
            const display_row = message_row - active_row_offset;
            const message_x: c_int = origin_x;
            const message_y: c_int = origin_y + @as(c_int, @intCast(display_row)) * cell_height_actual;
            const fg_color = theme.chromeTextDim();

            var offset_x = message_x;
            for (message) |ch| {
                try font.renderGlyph(ch, offset_x, message_y, cell_width_actual, cell_height_actual, fg_color);
                offset_x += cell_width_actual;
            }
        }
    }
}

pub fn activeScreenRowOffset(term_rows: u16, visible_rows: usize, cursor_row: usize, is_grid_view: bool, is_viewing_scrollback: bool) usize {
    if (!is_grid_view or is_viewing_scrollback) return 0;
    if (visible_rows == 0) return 0;

    const total_rows: usize = @intCast(term_rows);
    if (visible_rows >= total_rows) return 0;
    if (cursor_row < visible_rows) return 0;

    return @min(cursor_row - visible_rows + 1, total_rows - visible_rows);
}

test "grid active screen rendering follows cursor row" {
    try std.testing.expectEqual(@as(usize, 0), activeScreenRowOffset(50, 50, 49, true, false));
    try std.testing.expectEqual(@as(usize, 0), activeScreenRowOffset(50, 20, 10, true, false));
    try std.testing.expectEqual(@as(usize, 11), activeScreenRowOffset(50, 20, 30, true, false));
    try std.testing.expectEqual(@as(usize, 30), activeScreenRowOffset(50, 20, 49, true, false));
    try std.testing.expectEqual(@as(usize, 0), activeScreenRowOffset(50, 20, 49, false, false));
    try std.testing.expectEqual(@as(usize, 0), activeScreenRowOffset(50, 20, 49, true, true));
    try std.testing.expectEqual(@as(usize, 0), activeScreenRowOffset(50, 0, 49, true, false));
}

/// What goes over a pane's text: the fade, the needs-you tint, the name bar and
/// the scrollbar.
fn renderSessionOverlays(
    renderer: *c.SDL_Renderer,
    bar_fonts: *const name_bar.Fonts,
    session: *SessionState,
    view: *SessionViewState,
    cache_entry: *RenderCache.Entry,
    rect: Rect,
    head: Head,
    is_focused: bool,
    current_time_ms: i64,
    is_grid_view: bool,
    theme: *const colors.Theme,
    ui_scale: f32,
) void {
    // The solid bar. Full view has nothing to tell the pane apart from.
    const picked = is_grid_view and is_focused and frame_window_focused;
    const has_attention = is_grid_view and view.attention;
    const needs_you = has_attention and view.status == .awaiting_approval;
    const under = Rect{ .x = rect.x, .y = rect.y + head.bar, .w = rect.w, .h = rect.h - head.bar };

    const faded = 1 - textOpacity(!frame_window_focused, is_grid_view, picked or needs_you);
    if (faded > 0) fillRect(renderer, under, theme.background, faded);
    if (needs_you) fillRect(renderer, under, theme.palette[3], needs_you_tint);
    if (is_grid_view) {
        const line = dpi.scale(1, ui_scale);
        fillRect(renderer, .{ .x = under.x + under.w - line, .y = under.y, .w = line, .h = under.h }, theme.foreground, divider_opacity);
    }

    const bar = Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = head.bar };
    const color = view.repo_color orelse colors.shadeToward(theme.foreground, theme.background, 0.4);
    fillRect(renderer, bar, theme.background, 1);
    // Under light text (dark theme), so darker than the grey the tint is made of.
    const solid = if (view.repo_color == null and !theme.isLight()) colors.shadeToward(theme.foreground, theme.background, 0.68) else color;
    fillRect(renderer, bar, if (picked) solid else color, if (picked) 1 else if (view.repo_color != null) bar_tint else bar_tint_grey);

    var room = bar.w;
    if (has_attention) {
        const box_w = @min(dpi.scale(status_box_pt, ui_scale), @divFloor(bar.w, 4));
        room -= box_w;
        const status = statusColor(view.status, theme, current_time_ms);
        fillRect(renderer, .{ .x = bar.x + room, .y = bar.y, .w = box_w, .h = bar.h }, status, @as(f32, @floatFromInt(status.a)) / 255);
    }
    const margin = dpi.scale(8, ui_scale);
    const white = c.SDL_Color{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const ink = if (!picked)
        (if (theme.isLight()) color else colors.shadeToward(color, white, bar_text_lift))
    else if (theme.isLight())
        white
    else if (view.repo_color == null) // on the solid grey
        c.SDL_Color{ .r = 240, .g = 240, .b = 240, .a = 255 }
    else
        c.SDL_Color{ .r = 29, .g = 29, .b = 27, .a = 255 };
    room -= margin * 2;
    const label = &cache_entry.label;
    label.update(renderer, bar_fonts, name_bar.Names.of(session), ink, room);
    if (label.texture) |tex| {
        const w = @min(label.w, room);
        if (w > 0) {
            const src = c.SDL_FRect{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(label.h) };
            const dst = c.SDL_FRect{ .x = @floatFromInt(bar.x + margin), .y = @floatFromInt(bar.y + @divFloor(bar.h - label.h, 2)), .w = src.w, .h = src.h };
            _ = c.SDL_RenderTexture(renderer, tex, &src, &dst);
        }
    }

    renderTerminalScrollbar(renderer, session, view, rect, head, theme, ui_scale);
}

/// The status box's colour; "needs you" pulses.
fn statusColor(status: app_state.SessionStatus, theme: *const colors.Theme, now_ms: i64) c.SDL_Color {
    var color = theme.palette[3];
    switch (status) {
        .awaiting_approval => {
            const phase = @as(f32, @floatFromInt(@mod(now_ms, 1000))) / 1000.0;
            color.a = @intFromFloat(205 + 50 * @sin(phase * 2.0 * std.math.pi));
        },
        .done => {
            const green = theme.palette[2];
            color = .{ .r = green.r -| 30, .g = green.g +| 30, .b = green.b -| 20, .a = 255 };
        },
        else => color.a = 255,
    }
    return color;
}

test "every tile but the focused or waiting one is fainter, all of them with Cadre in the background" {
    try std.testing.expectEqual(@as(f32, 1), textOpacity(false, true, true));
    try std.testing.expectEqual(unfocused_opacity, textOpacity(false, true, false));
    try std.testing.expectEqual(@as(f32, 1), textOpacity(false, false, false)); // full view
    try std.testing.expectEqual(away_opacity, textOpacity(true, false, false));
    try std.testing.expectEqual(away_opacity, textOpacity(true, true, false));
}

fn renderTerminalScrollbar(
    renderer: *c.SDL_Renderer,
    session: *SessionState,
    view: *SessionViewState,
    rect: Rect,
    head: Head,
    theme: *const colors.Theme,
    ui_scale: f32,
) void {
    if (!session.isVisible()) {
        view.terminal_scrollbar.hideNow();
        return;
    }
    const terminal = session.terminal orelse {
        view.terminal_scrollbar.hideNow();
        return;
    };
    const content_rect = pane_frame.contentUnder(rect, head, ui_scale) orelse {
        view.terminal_scrollbar.hideNow();
        return;
    };
    const bar = terminal.screens.active.pages.scrollbar();
    const metrics = scrollbar.Metrics.init(
        @as(f32, @floatFromInt(bar.total)),
        @as(f32, @floatFromInt(bar.offset)),
        @as(f32, @floatFromInt(bar.len)),
    );
    const layout = scrollbar.computeLayout(content_rect, ui_scale, metrics) orelse {
        view.terminal_scrollbar.hideNow();
        return;
    };
    scrollbar.render(renderer, layout, theme, &view.terminal_scrollbar);
    view.terminal_scrollbar.markDrawn();
}

fn releaseCacheTexture(cache_entry: *RenderCache.Entry) void {
    if (cache_entry.texture) |tex| {
        c.SDL_DestroyTexture(tex);
        cache_entry.texture = null;
    }
    cache_entry.width = 0;
    cache_entry.height = 0;
    cache_entry.cache_epoch = 0;
    cache_entry.cache_composition = .content_only;
    cache_entry.cache_render_mode = .full;
}

/// Returns the session's own VT dimensions, or the passed-in fallback when the
/// session hasn't been spawned yet (no terminal). Used so each grid tile and
/// panning rect renders at the session's actual cell count instead of the
/// process-global "full size" hint.
fn sessionTermDims(session: *const SessionState, fallback_cols: u16, fallback_rows: u16) struct { cols: u16, rows: u16 } {
    if (session.terminal) |t| return .{ .cols = t.cols, .rows = t.rows };
    return .{ .cols = fallback_cols, .rows = fallback_rows };
}

fn releaseNonFocusedCaches(render_cache: *RenderCache, focused_session: usize) void {
    for (render_cache.entries, 0..) |*cache_entry, idx| {
        if (idx == focused_session) continue;
        releaseCacheTexture(cache_entry);
    }
}

fn ensureCacheTexture(renderer: *c.SDL_Renderer, cache_entry: *RenderCache.Entry, session: *SessionState, width: c_int, height: c_int) bool {
    if (cache_entry.texture) |tex| {
        if (cache_entry.width == width and cache_entry.height == height) {
            return true;
        }
        log.debug("destroying cache for session {d} (resize)", .{session.id});
        _ = tex;
        releaseCacheTexture(cache_entry);
    }

    log.debug("creating cache for session {d} spawned={}", .{ session.id, session.spawned });
    const tex = c.SDL_CreateTexture(renderer, c.SDL_PIXELFORMAT_RGBA8888, c.SDL_TEXTUREACCESS_TARGET, width, height) orelse {
        std.debug.print("Failed to create cache texture {d}x{d} for session {d}: {s}\n", .{ width, height, session.id, c.SDL_GetError() });
        return false;
    };
    _ = c.SDL_SetTextureBlendMode(tex, c.SDL_BLENDMODE_BLEND);
    cache_entry.texture = tex;
    cache_entry.width = width;
    cache_entry.height = height;
    cache_entry.cache_epoch = 0;
    cache_entry.cache_composition = .content_only;
    cache_entry.cache_render_mode = .full;
    return true;
}

const WaveEffect = struct {
    elapsed_ms: f32,
    amplitude: f32,
    total_ms: f32,
};

fn currentWaveEffect(view: *const SessionViewState, current_time_ms: i64) ?WaveEffect {
    const wave_total: f32 = @floatFromInt(session_interaction.wave_total_ms);
    const nav_wave_total: f32 = @floatFromInt(session_interaction.nav_wave_total_ms);

    const wave_active = view.wave_start_time > 0 and current_time_ms >= view.wave_start_time;
    const wave_elapsed_ms: f32 = if (wave_active) @as(f32, @floatFromInt(current_time_ms - view.wave_start_time)) else 0;
    const is_waving = wave_active and wave_elapsed_ms < wave_total;

    const nav_wave_active = view.nav_wave_start_time > 0 and current_time_ms >= view.nav_wave_start_time;
    const nav_wave_elapsed_ms: f32 = if (nav_wave_active) @as(f32, @floatFromInt(current_time_ms - view.nav_wave_start_time)) else 0;
    const is_nav_waving = nav_wave_active and nav_wave_elapsed_ms < nav_wave_total;

    if (is_waving) {
        return .{
            .elapsed_ms = wave_elapsed_ms,
            .amplitude = session_interaction.wave_amplitude,
            .total_ms = wave_total,
        };
    }
    if (is_nav_waving) {
        return .{
            .elapsed_ms = nav_wave_elapsed_ms,
            .amplitude = session_interaction.nav_wave_amplitude,
            .total_ms = nav_wave_total,
        };
    }
    return null;
}

fn cacheComposition(cache_overlays: bool) RenderCache.CacheComposition {
    return if (cache_overlays) .content_and_overlays else .content_only;
}

fn cacheRenderMode(is_grid_view: bool) RenderCache.CacheRenderMode {
    return if (is_grid_view) .grid else .full;
}

fn cacheNeedsRefresh(
    cache_entry: *const RenderCache.Entry,
    session_epoch: u64,
    composition: RenderCache.CacheComposition,
    render_mode: RenderCache.CacheRenderMode,
) bool {
    return cache_entry.cache_epoch != session_epoch or cache_entry.cache_composition != composition or cache_entry.cache_render_mode != render_mode;
}

/// DEC mode 2026 (synchronized output): while a session has the mode set, the
/// app expects the terminal to suppress intermediate frames until it sends the
/// closing `\e[?2026l`. We do that by reusing the last cached texture for that
/// session instead of refreshing from the in-progress vt model. Skipped when
/// the cache has no texture yet (initial render must run), or when the
/// requested composition differs from the cached one — a composition change
/// means an overlay/wave needs to bake into the next frame, and that takes
/// priority over sync atomicity. Render-mode mismatches do NOT drop the hold:
/// holding the previous cache at a different size keeps the display stable
/// across grid↔full toggles that happen mid-sync, and one clean refresh runs
/// when `\e[?2026l` arrives.
fn synchronizedOutputHoldsCache(
    session: *const SessionState,
    cache_entry: *const RenderCache.Entry,
    requested_composition: RenderCache.CacheComposition,
) bool {
    if (cache_entry.cache_epoch == 0) return false;
    if (cache_entry.cache_composition != requested_composition) return false;
    const terminal = session.terminal orelse return false;
    return terminal.modes.get(.synchronized_output);
}

fn refreshSessionCacheTexture(
    renderer: *c.SDL_Renderer,
    bar_fonts: *const name_bar.Fonts,
    session: *SessionState,
    view: *SessionViewState,
    cache_entry: *RenderCache.Entry,
    rect: Rect,
    head: Head,
    scale: f32,
    is_focused: bool,
    font: *font_mod.Font,
    term_cols: u16,
    term_rows: u16,
    current_time_ms: i64,
    cache_overlays: bool,
    composition: RenderCache.CacheComposition,
    is_grid_view: bool,
    theme: *const colors.Theme,
    ui_scale: f32,
) RenderError!void {
    log.debug("rendering to cache: session={d} spawned={} focused={}", .{ session.id, session.spawned, is_focused });
    const render_mode = cacheRenderMode(is_grid_view);
    const previous_target = c.SDL_GetRenderTarget(renderer);
    defer _ = c.SDL_SetRenderTarget(renderer, previous_target);

    const tex = cache_entry.texture orelse return;
    _ = c.SDL_SetRenderTarget(renderer, tex);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_NONE);
    _ = c.SDL_SetRenderDrawColor(renderer, theme.background.r, theme.background.g, theme.background.b, 255);
    _ = c.SDL_RenderClear(renderer);

    const local_rect = Rect{ .x = 0, .y = 0, .w = rect.w, .h = rect.h };
    try renderSessionContent(renderer, session, view, local_rect, head, scale, is_focused, font, term_cols, term_rows, current_time_ms, is_grid_view, theme, ui_scale);
    if (cache_overlays) {
        renderSessionOverlays(renderer, bar_fonts, session, view, cache_entry, local_rect, head, is_focused, current_time_ms, is_grid_view, theme, ui_scale);
    }
    cache_entry.cache_epoch = session.render_epoch;
    cache_entry.cache_composition = composition;
    cache_entry.cache_render_mode = render_mode;
}

fn renderCachedTexture(renderer: *c.SDL_Renderer, tex: *c.SDL_Texture, rect: Rect) void {
    const dest_rect = c.SDL_FRect{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.w),
        .h = @floatFromInt(rect.h),
    };
    _ = c.SDL_RenderTexture(renderer, tex, null, &dest_rect);
}

fn renderSessionCached(
    renderer: *c.SDL_Renderer,
    bar_fonts: *const name_bar.Fonts,
    session: *SessionState,
    view: *SessionViewState,
    cache_entry: *RenderCache.Entry,
    rect: Rect,
    head: Head,
    scale: f32,
    is_focused: bool,
    render_overlays: bool,
    wave_effect: ?WaveEffect,
    font: *font_mod.Font,
    term_cols: u16,
    term_rows: u16,
    current_time_ms: i64,
    is_grid_view: bool,
    theme: *const colors.Theme,
    ui_scale: f32,
) RenderError!void {
    if (!session.isVisible()) {
        cache_entry.presented_epoch = session.render_epoch;
        return;
    }

    const cache_overlays = render_overlays and wave_effect != null;
    const composition = cacheComposition(cache_overlays);
    const render_mode = cacheRenderMode(is_grid_view);

    const can_cache = ensureCacheTexture(renderer, cache_entry, session, rect.w, rect.h);
    if (can_cache) {
        if (cache_entry.texture) |tex| {
            const sync_holding = synchronizedOutputHoldsCache(session, cache_entry, composition);
            if (!sync_holding and cacheNeedsRefresh(cache_entry, session.render_epoch, composition, render_mode)) {
                try refreshSessionCacheTexture(renderer, bar_fonts, session, view, cache_entry, rect, head, scale, is_focused, font, term_cols, term_rows, current_time_ms, cache_overlays, composition, is_grid_view, theme, ui_scale);
            }

            if (wave_effect) |wave| {
                renderWaveStrips(renderer, tex, rect, wave.elapsed_ms, wave.amplitude, wave.total_ms);
            } else {
                renderCachedTexture(renderer, tex, rect);
            }

            if (render_overlays and composition == .content_only) {
                renderSessionOverlays(renderer, bar_fonts, session, view, cache_entry, rect, head, is_focused, current_time_ms, is_grid_view, theme, ui_scale);
            }
            cache_entry.presented_epoch = session.render_epoch;
            return;
        }
    }

    if (render_overlays) {
        try renderSession(renderer, bar_fonts, session, view, cache_entry, rect, head, scale, is_focused, font, term_cols, term_rows, current_time_ms, is_grid_view, theme, ui_scale);
        return;
    }

    try renderSessionContent(renderer, session, view, rect, head, scale, is_focused, font, term_cols, term_rows, current_time_ms, is_grid_view, theme, ui_scale);
    cache_entry.presented_epoch = session.render_epoch;
}

/// Render the cached tile texture in horizontal strips with per-strip wave scaling.
/// The wave sweeps from bottom to top: bottom strips animate first, top strips last.
/// Only the width of each strip is scaled (centered horizontally), preserving vertical layout.
fn renderWaveStrips(
    renderer: *c.SDL_Renderer,
    tex: *c.SDL_Texture,
    rect: Rect,
    wave_elapsed_ms: f32,
    amplitude: f32,
    total_ms: f32,
) void {
    const total: f32 = total_ms;
    const row_anim: f32 = @floatFromInt(session_interaction.wave_row_anim_ms);
    const strip_h: c_int = @intCast(session_interaction.wave_strip_height);
    const tile_h = rect.h;
    const tile_w = rect.w;
    if (tile_h <= 0 or tile_w <= 0) return;

    const num_strips: c_int = @divTrunc(tile_h + strip_h - 1, strip_h);
    const stagger: f32 = total - row_anim;
    const num_strips_f: f32 = @floatFromInt(@max(1, num_strips - 1));
    const tile_w_f: f32 = @floatFromInt(tile_w);

    var i: c_int = 0;
    while (i < num_strips) : (i += 1) {
        const src_y = i * strip_h;
        const src_h = @min(strip_h, tile_h - src_y);
        if (src_h <= 0) break;

        // Bottom strips (high i) animate first → strip_frac=0 for bottom, 1 for top
        const strip_frac: f32 = @as(f32, @floatFromInt(num_strips - 1 - i)) / num_strips_f;
        const delay: f32 = strip_frac * stagger;
        const strip_t: f32 = wave_elapsed_ms - delay;

        // Envelope: taper amplitude to zero at top and bottom edges so corners stay fixed
        const pos_frac: f32 = @as(f32, @floatFromInt(i)) / num_strips_f;
        const envelope: f32 = @sin(pos_frac * std.math.pi);

        var scale: f32 = 1.0;
        if (strip_t > 0 and strip_t < row_anim) {
            const t: f32 = strip_t / row_anim;
            scale = 1.0 + amplitude * envelope * @sin(t * std.math.pi);
        }

        const scaled_w: f32 = tile_w_f * scale;
        const x_offset: f32 = (tile_w_f - scaled_w) * 0.5;

        const src_rect = c.SDL_FRect{
            .x = 0,
            .y = @floatFromInt(src_y),
            .w = @floatFromInt(tile_w),
            .h = @floatFromInt(src_h),
        };
        const dst_rect = c.SDL_FRect{
            .x = @as(f32, @floatFromInt(rect.x)) + x_offset,
            .y = @floatFromInt(rect.y + src_y),
            .w = scaled_w,
            .h = @floatFromInt(src_h),
        };
        _ = c.SDL_RenderTexture(renderer, tex, &src_rect, &dst_rect);
    }
}

fn getCellColor(
    color: ghostty_vt.Style.Color,
    default: c.SDL_Color,
    palette: *const ghostty_vt.color.Palette,
) c.SDL_Color {
    return switch (color) {
        .none => default,
        .palette => |idx| {
            const rgb = palette[idx];
            return c.SDL_Color{
                .r = rgb.r,
                .g = rgb.g,
                .b = rgb.b,
                .a = 255,
            };
        },
        .rgb => |rgb| c.SDL_Color{
            .r = rgb.r,
            .g = rgb.g,
            .b = rgb.b,
            .a = 255,
        },
    };
}

test "getCellColor uses the live terminal palette for indexed colors" {
    var palette = ghostty_vt.color.default;
    palette[17] = .{ .r = 0x12, .g = 0x34, .b = 0x56 };

    const color = getCellColor(
        .{ .palette = 17 },
        .{ .r = 0xaa, .g = 0xbb, .b = 0xcc, .a = 255 },
        &palette,
    );

    try std.testing.expectEqual(@as(u8, 0x12), color.r);
    try std.testing.expectEqual(@as(u8, 0x34), color.g);
    try std.testing.expectEqual(@as(u8, 0x56), color.b);
    try std.testing.expectEqual(@as(u8, 255), color.a);
}

test "applyFaint blends toward the background, not toward black" {
    // Dark theme: light text dims to a darker shade, still above the bg.
    const dark_bg = c.SDL_Color{ .r = 38, .g = 38, .b = 36, .a = 255 };
    const light_fg = c.SDL_Color{ .r = 205, .g = 214, .b = 224, .a = 255 };
    const faint_dark = applyFaint(light_fg, dark_bg);
    try std.testing.expect(faint_dark.r > dark_bg.r and faint_dark.r < light_fg.r);

    // Light theme is the regression this guards: near-black text must dim toward
    // the LIGHT bg (get lighter), not toward black. The old `* 0.6` made it
    // darker — indistinguishable from body text — which would fail here.
    const light_bg = c.SDL_Color{ .r = 214, .g = 214, .b = 213, .a = 255 };
    const dark_fg = c.SDL_Color{ .r = 26, .g = 26, .b = 26, .a = 255 };
    const faint_light = applyFaint(dark_fg, light_bg);
    try std.testing.expect(faint_light.r > dark_fg.r); // lighter than the text
    try std.testing.expect(faint_light.r < light_bg.r); // but still dimmer than bg
}

test "cache refresh predicate stays clean for an unchanged content-only texture" {
    const entry = RenderCache.Entry{
        .cache_epoch = 42,
        .cache_composition = .content_only,
        .cache_render_mode = .full,
    };

    try std.testing.expect(!cacheNeedsRefresh(&entry, 42, cacheComposition(false), cacheRenderMode(false)));
}

test "cached session texture refreshes when the render epoch changes" {
    const entry = RenderCache.Entry{
        .cache_epoch = 41,
        .cache_composition = .content_only,
        .cache_render_mode = .full,
    };

    try std.testing.expect(cacheNeedsRefresh(&entry, 42, cacheComposition(false), cacheRenderMode(false)));
}

test "cached session texture refreshes when wave rendering needs overlays baked into the cache" {
    const entry = RenderCache.Entry{
        .cache_epoch = 42,
        .cache_composition = .content_only,
        .cache_render_mode = .full,
    };

    try std.testing.expect(cacheNeedsRefresh(&entry, 42, cacheComposition(true), cacheRenderMode(false)));
}

test "cached session texture refreshes when grid render mode changes" {
    const entry = RenderCache.Entry{
        .cache_epoch = 42,
        .cache_composition = .content_only,
        .cache_render_mode = .full,
    };

    try std.testing.expect(cacheNeedsRefresh(&entry, 42, cacheComposition(false), cacheRenderMode(true)));
}

fn flushRun(
    font: *font_mod.Font,
    buffer: []const u21,
    len: usize,
    x: c_int,
    y: c_int,
    cells: c_int,
    cell_width_actual: c_int,
    cell_height_actual: c_int,
    fg: c.SDL_Color,
    variant: FontVariant,
) RenderError!void {
    if (len == 0 or cells == 0) return;
    const draw_width = cell_width_actual * cells;
    try font.renderCluster(buffer[0..len], x, y, draw_width, cell_height_actual, fg, variant);
}

fn shouldFlushRun(
    run_len: usize,
    run_buf_cap: usize,
    cluster_len: usize,
    run_fg: c.SDL_Color,
    new_fg: c.SDL_Color,
    run_fallback: font_mod.Fallback,
    new_fallback: font_mod.Fallback,
    run_width_cells: c_int,
    new_width_cells: c_int,
    run_cells: c_int,
    cell_width_actual: c_int,
    run_variant: FontVariant,
    new_variant: FontVariant,
) bool {
    if (run_len == 0) return false;

    const color_changed = !colors.colorsEqual(run_fg, new_fg);
    const fallback_changed = run_fallback != new_fallback;
    const width_changed = run_width_cells != new_width_cells;
    const variant_changed = run_variant != new_variant;
    const would_overflow = run_len + cluster_len > run_buf_cap;
    const max_pixels: c_int = 16000;
    const would_be_too_wide = (run_cells + new_width_cells) * cell_width_actual > max_pixels;

    return color_changed or fallback_changed or width_changed or variant_changed or would_overflow or would_be_too_wide;
}

fn chooseVariant(style: ghostty_vt.Style) FontVariant {
    const flags = style.flags;
    if (flags.bold and flags.italic) return .bold_italic;
    if (flags.bold) return .bold;
    if (flags.italic) return .italic;
    return .regular;
}

/// Faint (SGR 2) blends the foreground toward the cell BACKGROUND, not toward
/// black. Scaling toward black only dims correctly on a dark theme; on a light
/// theme it darkens already-dark text into the body color, erasing the
/// distinction (e.g. Claude Code's autosuggest "ghost" text reads identical to
/// real input). Blending toward the bg dims correctly in either direction:
/// keeps `faint_factor` of the fg and pulls the rest toward the background.
fn applyFaint(color: c.SDL_Color, bg: c.SDL_Color) c.SDL_Color {
    const factor = faint_factor;
    const mix = struct {
        fn ch(fg: u8, b: u8, f: f32) u8 {
            const v = @as(f32, @floatFromInt(fg)) * f + @as(f32, @floatFromInt(b)) * (1.0 - f);
            return @intFromFloat(@max(0.0, @min(255.0, v)));
        }
    };
    return c.SDL_Color{
        .r = mix.ch(color.r, bg.r, factor),
        .g = mix.ch(color.g, bg.g, factor),
        .b = mix.ch(color.b, bg.b, factor),
        .a = color.a,
    };
}

fn colorLuma(color: c.SDL_Color) u16 {
    // Simple Rec. 601 luma approximation
    return @intCast((@as(u32, color.r) * 299 + @as(u32, color.g) * 587 + @as(u32, color.b) * 114) / 1000);
}

fn chooseCursorFg(theme: *const colors.Theme) c.SDL_Color {
    const cursor_luma = colorLuma(cursor_color);
    if (cursor_luma > 140) {
        const bg_luma = colorLuma(theme.background);
        if (bg_luma < 180) return theme.background;
        return dark_fallback;
    }
    return theme.foreground;
}

fn isFullCellGlyph(cp: u21) bool {
    return (cp >= 0x2580 and cp <= 0x259F) or (cp >= 0xE0B0 and cp <= 0xE0C8) or (cp == 0x2588);
}
