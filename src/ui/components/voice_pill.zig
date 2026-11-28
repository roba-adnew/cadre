const std = @import("std");
const c = @import("../../c.zig");
const types = @import("../types.zig");
const component = @import("../component.zig");
const geom = @import("../../geom.zig");
const primitives = @import("../../gfx/primitives.zig");
const icons = @import("../../gfx/icons.zig");
const expanding_overlay = @import("expanding_overlay.zig");
const ExpandingOverlay = expanding_overlay.ExpandingOverlay;

/// Top-right pill: voice readout of Claude's replies on or off in every
/// terminal at once (`UiHost.voice_on`). Each terminal's own switch is the mic
/// on the rule under its input box (composer.zig). Nothing shows when voice
/// isn't installed.
pub const VoicePillComponent = struct {
    allocator: std.mem.Allocator,
    // The slot is set by the pill group; size and margin match the other pills.
    overlay: ExpandingOverlay = ExpandingOverlay.init(0, 20, expanding_overlay.pill_size, expanding_overlay.pill_size, 1),
    hovered: bool = false,

    pub const vtable = component.UiComponent.VTable{
        .handleEvent = handleEvent,
        .hitTest = hitTest,
        .render = render,
        .deinit = deinit,
    };

    fn pillRect(self: *const VoicePillComponent, host: *const types.UiHost) geom.Rect {
        return self.overlay.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
    }

    fn handleEvent(ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, out: *types.UiActionQueue) bool {
        const self: *VoicePillComponent = @ptrCast(@alignCast(ptr));
        if (host.voice_on == null) {
            self.hovered = false;
            return false;
        }
        switch (event.type) {
            c.SDL_EVENT_MOUSE_MOTION => {
                self.hovered = geom.containsPoint(self.pillRect(host), @intFromFloat(event.motion.x), @intFromFloat(event.motion.y));
                return false;
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (geom.containsPoint(self.pillRect(host), @intFromFloat(event.button.x), @intFromFloat(event.button.y))) {
                    out.append(.ToggleVoice) catch |err| {
                        std.log.scoped(.voice_pill).warn("failed to queue the voice switch: {}", .{err});
                    };
                    return true;
                }
            },
            else => {},
        }
        return false;
    }

    fn hitTest(ptr: *anyopaque, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const self: *VoicePillComponent = @ptrCast(@alignCast(ptr));
        return host.voice_on != null and geom.containsPoint(self.pillRect(host), x, y);
    }

    fn render(ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, _: *types.UiAssets) void {
        const self: *VoicePillComponent = @ptrCast(@alignCast(ptr));
        const on = host.voice_on orelse return;
        const theme = host.theme;
        const rect = self.pillRect(host);
        const radius: c_int = 8;

        // Background and border as the other pills draw them.
        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        const fill = theme.surface(2);
        _ = c.SDL_SetRenderDrawColor(renderer, fill.r, fill.g, fill.b, 245);
        primitives.fillRoundedRect(renderer, rect, radius);
        if (self.hovered) {
            const tint = theme.hoverOverlay();
            _ = c.SDL_SetRenderDrawColor(renderer, tint.r, tint.g, tint.b, tint.a);
            primitives.fillRoundedRect(renderer, rect, radius);
        }
        _ = c.SDL_SetRenderDrawColor(renderer, theme.accent.r, theme.accent.g, theme.accent.b, 255);
        primitives.drawRoundedBorder(renderer, rect, radius);

        const inset = @divFloor(rect.w, 5);
        const icon_rect = geom.Rect{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - 2 * inset, .h = rect.h - 2 * inset };
        icons.mic(renderer, icon_rect, if (on) theme.foreground else theme.palette[9], !on, fill);
    }

    fn deinit(ptr: *anyopaque, _: *c.SDL_Renderer) void {
        const self: *VoicePillComponent = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }
};
