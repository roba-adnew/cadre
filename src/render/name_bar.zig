//! The text in a pane's name bar: repo, branch or worktree, agent.
const std = @import("std");
const c = @import("../c.zig");
const git_dir = @import("../git_dir.zig");

const log = std.log.scoped(.name_bar);

pub const text_pt: c_int = 13;

pub const Names = struct {
    repo: []const u8 = "",
    /// Empty on main.
    branch: []const u8 = "",
    agent: []const u8 = "",

    pub fn of(session: anytype) Names {
        const place: ?git_dir.Place = session.place;
        return .{
            .repo = if (place) |p| p.repo else session.cwd_basename orelse "",
            .branch = if (place) |p| p.branch else "",
            .agent = session.title orelse "",
        };
    }
};

const Weight = enum { regular, semibold, bold };

/// The system font in the bar's three weights.
pub const Fonts = struct {
    size: c_int = 0,
    faces: [3]?*c.TTF_Font = @splat(null),
    fallbacks: [2]?*c.TTF_Font = @splat(null),
    /// The font to use where there is no San Francisco (Linux).
    other_path: ?[:0]const u8 = null,

    const system_path = "/System/Library/Fonts/SFNS.ttf";
    /// SFNS.ttf's named weights, as FreeType numbers them (from 1).
    const instance = [3]i64{ 4, 6, 7 };

    pub fn deinit(self: *Fonts) void {
        for (&self.faces) |*face| close(face);
        for (&self.fallbacks) |*face| close(face);
        self.size = 0;
    }

    fn close(face: *?*c.TTF_Font) void {
        if (face.*) |f| c.TTF_CloseFont(f);
        face.* = null;
    }

    /// Open the fonts at `size` px, if they aren't already.
    pub fn use(self: *Fonts, size: c_int) void {
        if (self.size == size) return;
        self.deinit();
        self.size = size;
        const px: f32 = @floatFromInt(size);
        const others = [2][*:0]const u8{ "/System/Library/Fonts/Supplemental/Arial Unicode.ttf", "/System/Library/Fonts/Apple Color Emoji.ttc" };
        for (others, &self.fallbacks) |path, *face| face.* = c.TTF_OpenFont(path, px);
        for (instance, &self.faces) |number, *face| {
            face.* = openInstance(system_path, px, number) orelse if (self.other_path) |path| c.TTF_OpenFont(path.ptr, px) else null;
            const f = face.* orelse {
                log.warn("no font for the name bars: {s}", .{c.SDL_GetError()});
                continue;
            };
            for (self.fallbacks) |other| {
                if (other) |o| {
                    if (!c.TTF_AddFallbackFont(f, o)) log.warn("failed to add a fallback font: {s}", .{c.SDL_GetError()});
                }
            }
        }
    }

    fn openInstance(path: [:0]const u8, px: f32, number: i64) ?*c.TTF_Font {
        const props = c.SDL_CreateProperties();
        if (props == 0) return null;
        defer c.SDL_DestroyProperties(props);
        if (!c.SDL_SetStringProperty(props, c.TTF_PROP_FONT_CREATE_FILENAME_STRING, path.ptr) or
            !c.SDL_SetFloatProperty(props, c.TTF_PROP_FONT_CREATE_SIZE_FLOAT, px) or
            !c.SDL_SetNumberProperty(props, c.TTF_PROP_FONT_CREATE_FACE_NUMBER, number << 16)) return null;
        return c.TTF_OpenFontWithProperties(props);
    }

    fn width(self: *const Fonts, text: []const u8, weight: Weight) c_int {
        if (text.len == 0) return 0;
        const font = self.faces[@intFromEnum(weight)] orelse return 0;
        var w: c_int = 0;
        var h: c_int = 0;
        if (!c.TTF_GetStringSize(font, text.ptr, text.len, &w, &h)) return 0;
        return w;
    }
};

const Part = struct {
    text: []const u8,
    weight: Weight = .regular,
    alpha: u8 = 255,
};

/// `names` cut to fit `room` px, longest-lived last: the branch gives way
/// first, then a long agent name, then the repo. `measure.width(text, weight)`.
const Fitted = struct {
    bufs: [3][256]u8 = undefined,
    lens: [3]usize = @splat(0),
    cut: [3]bool = @splat(false),

    const weights = [3]Weight{ .bold, .regular, .semibold };
    const repo = 0;
    const branch = 1;
    const agent = 2;

    fn init(names: Names, measure: anytype, room: c_int) Fitted {
        var self = Fitted{};
        for ([3][]const u8{ names.repo, names.branch, names.agent }, 0..) |name, i| {
            // Room for the "…"; a cut never lands inside a character.
            var n = @min(name.len, self.bufs[i].len - ellipsis.len);
            while (n < name.len and n > 0 and name[n] & 0xc0 == 0x80) n -= 1;
            @memcpy(self.bufs[i][0..n], name[0..n]);
            self.lens[i] = n;
        }
        const steps = [_]struct { usize, usize }{ .{ branch, 4 }, .{ agent, 16 }, .{ repo, 4 }, .{ agent, 4 } };
        for (steps) |step| {
            const i, const least = step;
            while (self.total(measure) > room and self.chars(i) > least) self.dropChar(i);
            if (i == branch and self.total(measure) > room) self.lens[i] = 0;
        }
        return self;
    }

    const ellipsis = "\u{2026}";

    fn body(self: *const Fitted, i: usize) []const u8 {
        const len = self.lens[i];
        return self.bufs[i][0..if (self.cut[i] and len > 0) len - ellipsis.len else len];
    }

    fn chars(self: *const Fitted, i: usize) usize {
        return std.unicode.utf8CountCodepoints(self.body(i)) catch self.body(i).len;
    }

    fn dropChar(self: *Fitted, i: usize) void {
        const old = self.body(i);
        var n = old.len - 1;
        while (n > 0 and old[n] & 0xc0 == 0x80) n -= 1;
        n = std.mem.trimRight(u8, old[0..n], " ").len;
        @memcpy(self.bufs[i][n..][0..ellipsis.len], ellipsis);
        self.lens[i] = n + ellipsis.len;
        self.cut[i] = true;
    }

    fn parts(self: *const Fitted, buf: *[5]Part) []const Part {
        var n: usize = 0;
        for (0..3) |i| {
            if (self.lens[i] == 0) continue;
            if (n > 0) {
                buf[n] = .{ .text = if (i == branch) " \u{203a} " else " \u{b7} ", .weight = .bold }; // any lighter and the dot is gone at 1x
                n += 1;
            }
            buf[n] = .{ .text = self.bufs[i][0..self.lens[i]], .weight = weights[i], .alpha = if (i == branch) 204 else 255 };
            n += 1;
        }
        return buf[0..n];
    }

    fn total(self: *const Fitted, measure: anytype) c_int {
        var buf: [5]Part = undefined;
        var sum: c_int = 0;
        for (self.parts(&buf)) |part| sum += measure.width(part.text, part.weight);
        return sum;
    }
};

/// One pane's bar text, drawn once and kept until something in it changes.
pub const Label = struct {
    texture: ?*c.SDL_Texture = null,
    w: c_int = 0,
    h: c_int = 0,
    key: u64 = 0,

    pub fn deinit(self: *Label) void {
        if (self.texture) |t| c.SDL_DestroyTexture(t);
        self.* = .{};
    }

    pub fn update(self: *Label, renderer: *c.SDL_Renderer, fonts: *const Fonts, names: Names, color: c.SDL_Color, room: c_int) void {
        var hasher = std.hash.Wyhash.init(0);
        for ([_][]const u8{ names.repo, names.branch, names.agent }) |s| {
            hasher.update(s);
            hasher.update(&.{0});
        }
        hasher.update(std.mem.asBytes(&[5]c_int{ color.r, color.g, color.b, room, fonts.size }));
        const key = hasher.final() | 1; // never the empty label's 0
        if (key == self.key) return;
        self.deinit();
        self.key = key;
        self.draw(renderer, fonts, Fitted.init(names, fonts, room), color);
    }

    fn draw(self: *Label, renderer: *c.SDL_Renderer, fonts: *const Fonts, fitted: Fitted, color: c.SDL_Color) void {
        const w = fitted.total(fonts);
        if (w <= 0) return;
        var buf: [5]Part = undefined;
        var sheet: ?*c.SDL_Surface = null;
        defer if (sheet) |s| c.SDL_DestroySurface(s);
        var x: c_int = 0;
        for (fitted.parts(&buf)) |part| {
            const font = fonts.faces[@intFromEnum(part.weight)] orelse continue;
            const text = c.TTF_RenderText_Blended(font, part.text.ptr, part.text.len, .{ .r = color.r, .g = color.g, .b = color.b, .a = part.alpha }) orelse {
                log.warn("failed to draw a name bar's text: {s}", .{c.SDL_GetError()});
                continue;
            };
            defer c.SDL_DestroySurface(text);
            if (sheet == null) sheet = c.SDL_CreateSurface(w, text.*.h, text.*.format);
            const target = sheet orelse return;
            // Side by side, never overlapping: copy the pixels, alpha and all.
            _ = c.SDL_SetSurfaceBlendMode(text, c.SDL_BLENDMODE_NONE);
            _ = c.SDL_BlitSurface(text, null, target, &c.SDL_Rect{ .x = x, .y = 0, .w = text.*.w, .h = text.*.h });
            x += fonts.width(part.text, part.weight);
        }
        const surface = sheet orelse return;
        self.texture = c.SDL_CreateTextureFromSurface(renderer, surface) orelse {
            log.warn("failed to make a name bar's texture: {s}", .{c.SDL_GetError()});
            return;
        };
        self.w = surface.*.w;
        self.h = surface.*.h;
    }
};

/// Every character is 10 px wide.
const TestMeasure = struct {
    fn width(_: TestMeasure, text: []const u8, _: Weight) c_int {
        return 10 * @as(c_int, @intCast(std.unicode.utf8CountCodepoints(text) catch text.len));
    }
};

fn expectFitted(want: []const u8, names: Names, room_chars: c_int) !void {
    const fitted = Fitted.init(names, TestMeasure{}, room_chars * 10);
    var parts: [5]Part = undefined;
    var out: [512]u8 = undefined;
    var n: usize = 0;
    for (fitted.parts(&parts)) |part| {
        @memcpy(out[n..][0..part.text.len], part.text);
        n += part.text.len;
    }
    try std.testing.expectEqualStrings(want, out[0..n]);
}

test "a bar's names give way branch first, then a long agent, then the repo" {
    const names = Names{ .repo = "orchard", .branch = "launch-design", .agent = "creative" };
    try expectFitted("orchard › launch-design · creative", names, 34);
    try expectFitted("orchard › launch… · creative", names, 28);
    try expectFitted("orchard · creative", names, 20);
    try expectFitted("orch… · creative", names, 16);
    try expectFitted("orch… · crea…", names, 5); // no shorter than this; the bar clips it
    const long = Names{ .repo = "lantern", .agent = "Compare ways to sort the harvest list" };
    try expectFitted("lantern · Compare ways to sor…", long, 30);
    try expectFitted("orchard", .{ .repo = "orchard" }, 30);
    try expectFitted("dev", .{ .agent = "dev" }, 30);
    try expectFitted("", .{}, 30);
    // Cut between characters, not inside one.
    try expectFitted("éééé…", .{ .repo = "éééééé" }, 5);
}
