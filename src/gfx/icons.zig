//! Small icons drawn from shapes, sized to the rect they are given: the
//! buttons on the rule under Claude's input box (composer.zig).

const std = @import("std");
const c = @import("../c.zig");
const geom = @import("../geom.zig");
const box_drawing = @import("box_drawing.zig");
const primitives = @import("primitives.zig");

const Rect = geom.Rect;

/// The icon's square, centred in its rect; icons are laid out in 0..1 of it.
const Square = struct {
    x: f32,
    y: f32,
    s: f32,

    /// `size` of the rect's shorter side. By-eye knob.
    const size: f32 = 0.8;

    fn of(rect: Rect) Square {
        const s = @as(f32, @floatFromInt(@min(rect.w, rect.h))) * size;
        return .{
            .x = @as(f32, @floatFromInt(rect.x)) + (@as(f32, @floatFromInt(rect.w)) - s) / 2,
            .y = @as(f32, @floatFromInt(rect.y)) + (@as(f32, @floatFromInt(rect.h)) - s) / 2,
            .s = s,
        };
    }

    fn px(self: Square, u: f32) f32 {
        return self.x + u * self.s;
    }

    fn py(self: Square, v: f32) f32 {
        return self.y + v * self.s;
    }

    fn stroke(self: Square) f32 {
        return @max(1.5, self.s / 12);
    }

    fn line(self: Square, renderer: *c.SDL_Renderer, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, color: c.SDL_Color) void {
        box_drawing.drawThickLine(renderer, self.px(x0), self.py(y0), self.px(x1), self.py(y1), width, color);
    }
};

fn vertex(x: f32, y: f32, color: c.SDL_Color) c.SDL_Vertex {
    return .{
        .position = .{ .x = x, .y = y },
        .color = .{
            .r = @as(f32, @floatFromInt(color.r)) / 255.0,
            .g = @as(f32, @floatFromInt(color.g)) / 255.0,
            .b = @as(f32, @floatFromInt(color.b)) / 255.0,
            .a = 1,
        },
        .tex_coord = .{ .x = 0, .y = 0 },
    };
}

/// A microphone; `slashed` crosses it out, with a gap of `background` either
/// side of the slash.
pub fn mic(renderer: *c.SDL_Renderer, rect: Rect, color: c.SDL_Color, slashed: bool, background: c.SDL_Color) void {
    const q = Square.of(rect);
    const w = q.stroke();
    _ = c.SDL_SetRenderDrawColor(renderer, color.r, color.g, color.b, 255);
    primitives.fillRoundedRect(renderer, .{
        .x = @intFromFloat(@round(q.px(0.38))),
        .y = @intFromFloat(@round(q.py(0.04))),
        .w = @intFromFloat(@round(0.24 * q.s)),
        .h = @intFromFloat(@round(0.52 * q.s)),
    }, @intFromFloat(@round(0.12 * q.s)));
    // The cradle under the head, then the stand.
    halfRing(renderer, q.px(0.5), q.py(0.36), 0.28 * q.s, w, color);
    q.line(renderer, 0.5, 0.64, 0.5, 0.9, w, color);
    q.line(renderer, 0.32, 0.9, 0.68, 0.9, w, color);
    if (!slashed) return;
    q.line(renderer, 0.12, 0.06, 0.88, 0.94, w * 2.2, background);
    q.line(renderer, 0.12, 0.06, 0.88, 0.94, w, color);
}

/// A pencil, point down to the left: writing in Cadre's own box.
pub fn pencil(renderer: *c.SDL_Renderer, rect: Rect, color: c.SDL_Color) void {
    const q = Square.of(rect);
    const half: f32 = 0.12;
    // Point, body and end, a sliver of gap between each.
    band(renderer, q, 0, 0.24, 0, half, color);
    band(renderer, q, 0.3, 0.78, half, half, color);
    band(renderer, q, 0.84, 1, half, half, color);
}

/// Three lines: a menu.
pub fn menu(renderer: *c.SDL_Renderer, rect: Rect, color: c.SDL_Color) void {
    const q = Square.of(rect);
    const w = q.stroke() * 1.1;
    for ([_]f32{ 0.24, 0.5, 0.76 }) |v| q.line(renderer, 0.16, v, 0.84, v, w, color);
}

/// A frame split evenly in four, "⊞": the grid's lines back to even spacing.
pub fn evenGrid(renderer: *c.SDL_Renderer, rect: Rect, color: c.SDL_Color) void {
    const q = Square.of(rect);
    const w = q.stroke();
    const lo: f32 = 0.16;
    const hi: f32 = 0.84;
    const half = w / (2 * q.s); // so the frame's strokes cover its corners
    q.line(renderer, lo - half, lo, hi + half, lo, w, color);
    q.line(renderer, lo - half, hi, hi + half, hi, w, color);
    q.line(renderer, lo, lo, lo, hi, w, color);
    q.line(renderer, hi, lo, hi, hi, w, color);
    q.line(renderer, 0.5, lo, 0.5, hi, w, color);
    q.line(renderer, lo, 0.5, hi, 0.5, w, color);
}

/// A shell prompt, ">_": typing into the terminal itself.
pub fn prompt(renderer: *c.SDL_Renderer, rect: Rect, color: c.SDL_Color) void {
    const q = Square.of(rect);
    const w = q.stroke() * 1.2;
    q.line(renderer, 0.14, 0.24, 0.46, 0.5, w, color);
    q.line(renderer, 0.46, 0.5, 0.14, 0.76, w, color);
    // Cover the notch where the two strokes meet.
    _ = c.SDL_SetRenderDrawColor(renderer, color.r, color.g, color.b, 255);
    _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{ .x = q.px(0.46) - w * 0.6, .y = q.py(0.5) - w * 0.4, .w = w * 0.8, .h = w * 0.8 });
    q.line(renderer, 0.54, 0.78, 0.88, 0.78, w, color);
}

/// The lower half of a ring of radius `r` (to the middle of its stroke).
fn halfRing(renderer: *c.SDL_Renderer, cx: f32, cy: f32, r: f32, w: f32, color: c.SDL_Color) void {
    const steps = 16;
    var verts: [(steps + 1) * 2]c.SDL_Vertex = undefined;
    var indices: [steps * 6]c_int = undefined;
    for (0..steps + 1) |i| {
        const a = std.math.pi * @as(f32, @floatFromInt(i)) / steps;
        verts[2 * i] = vertex(cx + @cos(a) * (r - w / 2), cy + @sin(a) * (r - w / 2), color);
        verts[2 * i + 1] = vertex(cx + @cos(a) * (r + w / 2), cy + @sin(a) * (r + w / 2), color);
    }
    for (0..steps) |i| {
        const b: c_int = @intCast(2 * i);
        indices[6 * i ..][0..6].* = .{ b, b + 1, b + 2, b + 1, b + 3, b + 2 };
    }
    _ = c.SDL_RenderGeometry(renderer, null, &verts, verts.len, &indices, indices.len);
}

/// The stretch `t0`..`t1` of a pencil lying from (0.12, 0.88) to (0.88,
/// 0.12) of `q`, `h0` and `h1` half as wide at its two ends.
fn band(renderer: *c.SDL_Renderer, q: Square, t0: f32, t1: f32, h0: f32, h1: f32, color: c.SDL_Color) void {
    const from = [2]f32{ 0.12, 0.88 };
    const to = [2]f32{ 0.88, 0.12 };
    const n = [2]f32{ std.math.sqrt1_2, std.math.sqrt1_2 }; // across it
    var verts: [4]c.SDL_Vertex = undefined;
    for ([_]f32{ t0, t1 }, [_]f32{ h0, h1 }, 0..) |t, h, i| {
        const u = from[0] + (to[0] - from[0]) * t;
        const v = from[1] + (to[1] - from[1]) * t;
        verts[2 * i] = vertex(q.px(u + n[0] * h), q.py(v + n[1] * h), color);
        verts[2 * i + 1] = vertex(q.px(u - n[0] * h), q.py(v - n[1] * h), color);
    }
    const indices = [_]c_int{ 0, 1, 2, 1, 3, 2 };
    _ = c.SDL_RenderGeometry(renderer, null, &verts, verts.len, &indices, indices.len);
}
