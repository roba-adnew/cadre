// Quick entry's box: a small floating panel of its own, near the bottom of
// the screen the pointer is on, over whatever app the user is in.
//
// It is a non-activating NSPanel: it takes the keyboard without making Cadre
// the active app, so the app underneath stays as it was and has the keyboard
// again once the panel is gone. It is drawn in the system's own material
// (Liquid Glass from macOS 26, the HUD material before) in the theme's light
// or dark. In it, an NSTextView to write in (real Mac editing, dictation,
// paste, IME) and, under it, a button that opens a menu of the agents the
// text can go to: one already running, or a new one, whose name can be
// written in the field beside it. Tab opens that menu from the text.
//
// It is not an SDL window. SDL never draws into it, and what is typed in it
// reaches no Cadre window: while a window SDL doesn't know has the keyboard,
// SDL's key events carry no window id and the runtime drops them. Return and
// Esc are taken by the text view's delegate and handed to the runtime through
// `take`, polled from the frame loop like the shortcut (macos_hotkey.zig).
//
// One panel per process, made the first time it is shown and kept. arm64
// macOS only; elsewhere `show` returns false.

const std = @import("std");
const builtin = @import("builtin");
const hotkey = @import("macos_hotkey.zig");

const log = std.log.scoped(.quick_panel);

pub const supported = builtin.os.tag == .macos and builtin.cpu.arch == .aarch64;

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// What the panel takes from the app's theme: light or dark (by its
/// background), and the caret. The rest is the system's.
pub const Colors = struct {
    background: Rgb,
    caret: Rgb,
};

/// A running agent an entry can go to.
pub const Agent = struct {
    /// Its terminal (`SessionState.id`).
    id: usize,
    name: []const u8,
    /// Its folder's name: agents are listed under their folder.
    folder: []const u8,
};

/// What the panel offers: the agents running, and a new one.
pub const Choices = struct {
    /// Each folder's together (`agentLessThan`).
    agents: []const Agent,
    /// The one picked to begin with (`Agent.id`); null for a new agent.
    picked: ?usize,
    /// What a new agent is called unless another name is written.
    new_name: []const u8,
    /// The folder a new agent starts in.
    place: []const u8,
};

pub const Target = union(enum) {
    /// The terminal (`Agent.id`) of an agent already running.
    agent: usize,
    /// A new agent, by the name as written. Allocated; the caller frees it.
    new: []u8,
};

pub const Event = union(enum) {
    /// Return: the text as written, and where it goes. The caller frees both.
    submit: struct { text: []u8, target: Target },
    /// Esc.
    cancel,
};

/// The longest name a new agent gets (Cadre Dispatch's limit too).
pub const agent_name_max = 60;

/// A rectangle in AppKit's screen points: the origin is the bottom-left
/// corner and y runs upward.
pub const Frame = struct { x: f64, y: f64, w: f64, h: f64 };

const width_pt: f64 = 680;
/// Kept free left and right of the panel on a screen narrower than it.
const side_margin_pt: f64 = 24;
const pad_pt: f64 = 12;
const caption_h_pt: f64 = 38;
/// The field grows with the text between these, then scrolls.
const min_field_pt: f64 = 40;
const max_field_pt: f64 = 240;
/// How far up the screen's usable height the panel's bottom edge sits.
/// By-eye knob for "close to the bottom".
const bottom_fraction: f64 = 0.10;
const radius_pt: f64 = 20;
const font_pt: f64 = 15;
const caption_font_pt: f64 = 11;
/// For the agent button and the name field.
const control_font_pt: f64 = 12;
const chevron_pt: f64 = 9;
const picker_max_pt: f64 = 260;
const name_w_pt: f64 = 200;
const row_gap_pt: f64 = 10;
const inset_w_pt: f64 = 8;
/// NSTextContainer's own padding left and right of each line: the row under
/// the text lines up with the text by it.
const line_pad_pt: f64 = 5;
const inset_h_pt: f64 = 10;
/// After Esc closes the panel, its key-up is swallowed for this long (see
/// `swallowsKey`); a later Esc is somebody else's.
const escape_up_ms: i64 = 2000;

const hint_text = "\u{21E5}  Agent      \u{21A9}  Send";

/// Where the panel goes on a screen whose usable area (without the menu bar
/// and the Dock) is `visible`: centred, its bottom edge a fixed share of the
/// height up from the bottom, as tall as `content_h` points of text need.
/// With y running upward, a taller panel grows upward from that edge.
pub fn panelFrame(visible: Frame, content_h: f64) Frame {
    const w = @max(0, @min(width_pt, visible.w - side_margin_pt * 2));
    return .{
        .x = visible.x + (visible.w - w) / 2,
        .y = visible.y + visible.h * bottom_fraction,
        .w = w,
        .h = panelHeight(content_h),
    };
}

pub fn panelHeight(content_h: f64) f64 {
    return pad_pt + std.math.clamp(content_h, min_field_pt, max_field_pt) + caption_h_pt;
}

pub const Command = enum {
    submit,
    cancel,
    /// A line break in the text.
    newline,
    /// Open the agent menu.
    pick,
    /// Taken, and nothing done.
    ignore,
    /// The text view's own business.
    pass,
};

/// What an editing command (the selector the text view's key bindings make of
/// a key) does in the panel. `has_text`: something other than blanks is written.
pub fn command(name: []const u8, shift: bool, option: bool, has_text: bool) Command {
    if (eql(name, "insertNewline:")) {
        if (shift or option) return .newline;
        return if (has_text) .submit else .ignore;
    }
    // Shift+Return arrives as insertLineBreak: (U+2028); a prompt wants "\n".
    if (eql(name, "insertLineBreak:") or eql(name, "insertParagraphSeparator:")) return .newline;
    if (eql(name, "cancelOperation:")) return .cancel;
    if (eql(name, "insertTab:") or eql(name, "insertBacktab:")) return .pick;
    return .pass;
}

pub const NameCommand = enum {
    cancel,
    /// The name is settled: on to the text.
    done,
    pass,
};

/// What an editing command does in the new agent's name field.
pub fn nameCommand(name: []const u8) NameCommand {
    if (eql(name, "cancelOperation:")) return .cancel;
    if (eql(name, "insertNewline:") or eql(name, "insertTab:") or eql(name, "insertBacktab:")) return .done;
    return .pass;
}

/// The order agents are listed in: folder, then name, case aside (the exact
/// bytes on a tie), as the hidden-terminals switcher and Cadre Dispatch do.
pub fn agentLessThan(_: void, a: Agent, b: Agent) bool {
    const by_folder = orderText(a.folder, b.folder);
    if (by_folder != .eq) return by_folder == .lt;
    const by_name = orderText(a.name, b.name);
    if (by_name != .eq) return by_name == .lt;
    return a.id < b.id;
}

fn orderText(a: []const u8, b: []const u8) std.math.Order {
    const folded = std.ascii.orderIgnoreCase(a, b);
    return if (folded != .eq) folded else std.mem.order(u8, a, b);
}

/// The name a new agent gets for one as `written`: it ends up in a shell
/// command and in Dispatch's lists, so letters, digits, '.', '_' and '-' stay,
/// anything else becomes a '-', it starts with a letter or digit, and it is
/// `agent_name_max` long at most. Empty when nothing usable was written.
pub fn agentName(buf: *[agent_name_max]u8, written_name: []const u8) []const u8 {
    var len: usize = 0;
    for (std.mem.trim(u8, written_name, " \t\r\n")) |ch| {
        if (len == buf.len) break;
        const keep = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-';
        if (len == 0 and !std.ascii.isAlphanumeric(ch)) continue;
        buf[len] = if (keep) ch else '-';
        len += 1;
    }
    return std.mem.trimRight(u8, buf[0..len], "-");
}

pub const Edit = enum { select_all, copy, cut, paste, undo, redo };

/// The edit a Cmd key stands for. `chars`: the key without its modifiers.
/// No Edit menu gives these keys their meaning in a panel like this one.
pub fn keyEquivalent(chars: []const u8, shift: bool) ?Edit {
    if (chars.len != 1) return null;
    return switch (std.ascii.toLower(chars[0])) {
        'a' => .select_all,
        'c' => .copy,
        'x' => .cut,
        'v' => .paste,
        'z' => if (shift) .redo else .undo,
        else => null,
    };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Impl = if (supported) AppKit else None;

/// Once, before the first `show`: how to break the frame loop's idle wait
/// when Return or Esc is pressed in the panel.
pub fn install(wake: hotkey.Wake) void {
    Impl.install(wake);
}

/// Show the panel, empty, with the keyboard in it, offering `choices`. False
/// when there is no panel to show.
pub fn show(choices: Choices, colors: Colors) bool {
    return Impl.show(choices, colors);
}

/// Take the panel away without a word to the runtime.
pub fn hide() void {
    Impl.hide();
}

pub fn isOpen() bool {
    return Impl.isOpen();
}

/// Give an open panel the keyboard again (the shortcut, pressed once more).
pub fn focus() void {
    Impl.focus();
}

/// What the user did in the panel since the last call, if anything. The
/// panel is already gone from the screen by then.
pub fn take(allocator: std.mem.Allocator) ?Event {
    return Impl.take(allocator);
}

/// Whether an SDL keyboard event is the panel's and must not reach a
/// terminal: any while the panel is up, and the key-up of the Esc that just
/// closed it (`escape_up`), which SDL can report against the Cadre window
/// that got the keyboard back, where a bare Esc key-up is sent to the shell.
pub fn swallowsKey(escape_up: bool) bool {
    return Impl.swallowsKey(escape_up);
}

const None = struct {
    fn install(_: hotkey.Wake) void {}
    fn show(_: Choices, _: Colors) bool {
        return false;
    }
    fn hide() void {}
    fn isOpen() bool {
        return false;
    }
    fn focus() void {}
    fn take(_: std.mem.Allocator) ?Event {
        return null;
    }
    fn swallowsKey(_: bool) bool {
        return false;
    }
};

const AppKit = struct {
    const objc = @import("objc.zig");
    const Id = objc.Id;
    const send = objc.send;
    const cls = objc.cls;

    const NSPoint = extern struct { x: f64, y: f64 };
    const NSSize = extern struct { w: f64, h: f64 };
    const NSRect = extern struct { x: f64, y: f64, w: f64, h: f64 };

    const flag_shift: usize = 1 << 17;
    const flag_option: usize = 1 << 19;
    const flag_cmd: usize = 1 << 20;
    const huge: f64 = 1.0e7;

    var panel: Id = null;
    var text: Id = null;
    /// Shows the agent picked; a click (or Tab) opens `agent_menu`.
    var agent_button: Id = null;
    var agent_menu: Id = null;
    /// The tag of the agent menu's item picked.
    var picked_tag: isize = new_tag;
    /// A new agent's name; shown while "New agent" is the one picked.
    var name_field: Id = null;
    var hint: Id = null;
    /// The text view takes a placeholder (an undocumented AppKit property).
    var has_placeholder = false;
    var wake: ?hotkey.Wake = null;
    var open = false;
    /// The agent menu is up: its Esc closes the menu, not the panel.
    var menu_open = false;
    var pending: enum { none, submit, cancel } = .none;
    /// When Esc closed the panel, until its key-up has been seen.
    var escape_closed_ms: ?i64 = null;

    /// The menu item for a new agent.
    const new_tag: isize = -1;
    var global_block: objc.Block = undefined;
    var local_block: objc.Block = undefined;

    const ns_key_down_mask: u64 = 1 << 10; // NSEventMaskKeyDown
    const escape_key_code: u16 = 53; // kVK_Escape

    fn install(on_event: hotkey.Wake) void {
        wake = on_event;
        // Esc closes the panel wherever the keyboard is, not only in it: in
        // another app (the global monitor, which hears keys only with the
        // Accessibility permission) or in a Cadre window (the local one).
        global_block = objc.Block.init(@ptrCast(&onGlobalKey));
        local_block = objc.Block.init(@ptrCast(&onLocalKey));
        const ns_event = cls("NSEvent");
        const global = send(Id, ns_event, "addGlobalMonitorForEventsMatchingMask:handler:", .{ ns_key_down_mask, @as(*anyopaque, &global_block) });
        const local = send(Id, ns_event, "addLocalMonitorForEventsMatchingMask:handler:", .{ ns_key_down_mask, @as(*anyopaque, &local_block) });
        if (global == null or local == null) log.warn("quick entry Esc monitor not installed (global={} local={})", .{ global != null, local != null });
    }

    fn onGlobalKey(_: *objc.Block, event: Id) callconv(.c) void {
        if (closesPanel(event)) close(.cancel);
    }

    fn onLocalKey(_: *objc.Block, event: Id) callconv(.c) Id {
        // In the panel itself Esc is the text view's first (it may be ending
        // an IME composition); cancelOperation: closes the panel from there.
        if (send(Id, event, "window", .{}) == panel or !closesPanel(event)) return event;
        close(.cancel);
        return null;
    }

    fn closesPanel(event: Id) bool {
        return open and !menu_open and send(u16, event, "keyCode", .{}) == escape_key_code;
    }

    fn isOpen() bool {
        return open;
    }

    fn show(choices: Choices, colors: Colors) bool {
        const pool = objc.Pool.push();
        defer pool.pop();
        if (!create()) {
            log.warn("quick entry panel unavailable", .{});
            return false;
        }
        pending = .none;
        menu_open = false;
        escape_closed_ms = null;
        applyColors(colors);
        send(void, text, "setString:", .{objc.string("")});
        fillMenu(choices);
        send(void, name_field, "setStringValue:", .{nsString(choices.new_name)});

        const frame = panelFrame(pointerScreen(), 0);
        send(void, panel, "setFrame:display:", .{ frame.x, frame.y, frame.w, frame.h, false });
        fitHeight();
        setPicked(if (choices.picked) |id| agentTag(id) else new_tag);
        // Regardless: Cadre is usually not the active app here, and stays so.
        send(void, panel, "orderFrontRegardless", .{});
        send(void, panel, "makeKeyWindow", .{});
        _ = send(bool, panel, "makeFirstResponder:", .{text});
        open = true;
        log.info("quick entry panel shown at {d:.0},{d:.0} ({d:.0} wide)", .{ frame.x, frame.y, frame.w });
        return true;
    }

    fn hide() void {
        if (!open) return;
        const pool = objc.Pool.push();
        defer pool.pop();
        open = false;
        pending = .none;
        send(void, panel, "orderOut:", .{@as(Id, null)});
        send(void, text, "setString:", .{objc.string("")});
    }

    fn focus() void {
        if (!open) return;
        send(void, panel, "orderFrontRegardless", .{});
        send(void, panel, "makeKeyWindow", .{});
    }

    fn take(allocator: std.mem.Allocator) ?Event {
        const kind = pending;
        if (kind == .none) return null;
        pending = .none;
        const pool = objc.Pool.push();
        defer pool.pop();
        defer send(void, text, "setString:", .{objc.string("")});
        if (kind == .cancel) return .cancel;
        const copy = allocator.dupe(u8, written()) catch |err| {
            // Nothing to send: let the runtime close the terminal it started.
            log.warn("failed to copy the quick entry text: {}", .{err});
            return .cancel;
        };
        const tag = picked_tag;
        if (tag > 0) return .{ .submit = .{ .text = copy, .target = .{ .agent = @intCast(tag - 1) } } };
        const name_utf8 = send(?[*:0]const u8, send(Id, name_field, "stringValue", .{}), "UTF8String", .{}) orelse "";
        const name = allocator.dupe(u8, std.mem.span(name_utf8)) catch |err| {
            log.warn("failed to copy the quick entry agent's name: {}", .{err});
            allocator.free(copy);
            return .cancel;
        };
        return .{ .submit = .{ .text = copy, .target = .{ .new = name } } };
    }

    fn swallowsKey(escape_up: bool) bool {
        if (open) return true;
        if (!escape_up) return false;
        const closed = escape_closed_ms orelse return false;
        escape_closed_ms = null;
        return std.time.milliTimestamp() - closed < escape_up_ms;
    }

    /// Return or Esc in the panel: off the screen at once, the runtime told
    /// on its next frame.
    fn close(kind: @TypeOf(pending)) void {
        open = false;
        pending = kind;
        if (kind == .cancel) escape_closed_ms = std.time.milliTimestamp();
        send(void, panel, "orderOut:", .{@as(Id, null)});
        log.info("quick entry panel closed ({s})", .{@tagName(kind)});
        if (wake) |w| w.callback(w.context);
    }

    /// The text view's text. Valid until the text changes or the pool drains.
    fn written() []const u8 {
        const utf8 = send(?[*:0]const u8, send(Id, text, "string", .{}), "UTF8String", .{}) orelse return "";
        return std.mem.span(utf8);
    }

    fn create() bool {
        if (panel != null) return true;
        const panel_cls = panelClass() orelse return false;
        const delegate_cls = delegateClass() orelse return false;

        const h = panelHeight(0);
        // Borderless, and non-activating: it can have the keyboard while
        // another app stays the active one. Only settable at creation.
        const style: usize = 1 << 7; // NSWindowStyleMaskNonactivatingPanel
        const p = send(Id, send(Id, panel_cls, "alloc", .{}), "initWithContentRect:styleMask:backing:defer:", .{
            @as(f64, 0), @as(f64, 0), width_pt, h,
            style,
            @as(usize, 2), // NSBackingStoreBuffered
            true,
        }) orelse return false;
        send(void, p, "setReleasedWhenClosed:", .{false});
        // A panel hides itself while its app is not the active one, by default.
        send(void, p, "setHidesOnDeactivate:", .{false});
        send(void, p, "setFloatingPanel:", .{true});
        // On whichever Space is showing, another app's full-screen one included.
        send(void, p, "setCollectionBehavior:", .{@as(usize, (1 << 0) | (1 << 8))}); // canJoinAllSpaces | fullScreenAuxiliary
        send(void, p, "setOpaque:", .{false});
        send(void, p, "setBackgroundColor:", .{send(Id, cls("NSColor"), "clearColor", .{})});
        send(void, p, "setHasShadow:", .{true});
        send(void, p, "setMovableByWindowBackground:", .{true});

        const content = makeCard(p, h) orelse return false;

        // The field sits above the caption row (y runs upward) and takes up
        // any change in the panel's size.
        const scroll = send(Id, objc.alloc("NSScrollView"), "initWithFrame:", .{ pad_pt, caption_h_pt, width_pt - pad_pt * 2, h - pad_pt - caption_h_pt }) orelse return false;
        send(void, scroll, "setHasVerticalScroller:", .{true});
        send(void, scroll, "setAutohidesScrollers:", .{true});
        send(void, scroll, "setBorderType:", .{@as(usize, 0)}); // NSNoBorder
        send(void, scroll, "setDrawsBackground:", .{false});
        send(void, scroll, "setAutoresizingMask:", .{@as(usize, 2 | 16)}); // width, height
        const size = send(NSSize, scroll, "contentSize", .{});

        const view = send(Id, objc.alloc("NSTextView"), "initWithFrame:", .{ @as(f64, 0), @as(f64, 0), size.w, size.h }) orelse return false;
        // Standard "text view in a scroll view" wiring: grow vertically, wrap
        // at the visible width.
        send(void, view, "setMinSize:", .{ @as(f64, 0), size.h });
        send(void, view, "setMaxSize:", .{ huge, huge });
        send(void, view, "setVerticallyResizable:", .{true});
        send(void, view, "setHorizontallyResizable:", .{false});
        send(void, view, "setAutoresizingMask:", .{@as(usize, 2)}); // width
        const container = send(Id, view, "textContainer", .{});
        send(void, container, "setContainerSize:", .{ size.w, huge });
        send(void, container, "setWidthTracksTextView:", .{true});
        // Plain text for a prompt, as in the composer (composer_view.zig).
        send(void, view, "setRichText:", .{false});
        send(void, view, "setImportsGraphics:", .{false});
        send(void, view, "setAllowsUndo:", .{true});
        send(void, view, "setAutomaticQuoteSubstitutionEnabled:", .{false});
        send(void, view, "setAutomaticDashSubstitutionEnabled:", .{false});
        send(void, view, "setAutomaticTextReplacementEnabled:", .{false});
        send(void, view, "setAutomaticSpellingCorrectionEnabled:", .{false});
        send(void, view, "setContinuousSpellCheckingEnabled:", .{true});
        send(void, view, "setDrawsBackground:", .{false});
        send(void, view, "setTextContainerInset:", .{ inset_w_pt, inset_h_pt });
        if (send(Id, cls("NSFont"), "systemFontOfSize:", .{font_pt})) |font| send(void, view, "setFont:", .{font});
        send(void, view, "setTextColor:", .{systemColor("labelColor")});
        has_placeholder = send(bool, view, "respondsToSelector:", .{sel("setPlaceholderAttributedString:")});
        const delegate = send(Id, send(Id, delegate_cls, "alloc", .{}), "init", .{});
        send(void, view, "setDelegate:", .{delegate});
        send(void, scroll, "setDocumentView:", .{view});
        send(void, content, "addSubview:", .{scroll});

        // The row under the text: the agent button, a new agent's name, and
        // what the keys do.
        const control_font = send(Id, cls("NSFont"), "systemFontOfSize:weight:", .{ control_font_pt, @as(f64, 0.23) }); // NSFontWeightMedium
        const button = send(Id, objc.alloc("NSButton"), "initWithFrame:", .{ @as(f64, 0), @as(f64, 0), picker_max_pt, @as(f64, 22) }) orelse return false;
        send(void, button, "setBordered:", .{false});
        if (control_font) |font| send(void, button, "setFont:", .{font});
        // Borderless, the tint colours the title and the chevron alike.
        send(void, button, "setContentTintColor:", .{systemColor("secondaryLabelColor")});
        const chevron_config = send(Id, cls("NSImageSymbolConfiguration"), "configurationWithPointSize:weight:", .{ chevron_pt, @as(f64, 0.3) }); // NSFontWeightSemibold
        const chevron = send(Id, cls("NSImage"), "imageWithSystemSymbolName:accessibilityDescription:", .{ objc.string("chevron.down"), @as(Id, null) });
        if (chevron != null) send(void, button, "setImage:", .{send(Id, chevron, "imageWithSymbolConfiguration:", .{chevron_config})});
        send(void, button, "setImagePosition:", .{@as(usize, 8)}); // NSImageTrailing
        send(void, button, "setImageHugsTitle:", .{true});
        send(void, button, "setTarget:", .{delegate});
        send(void, button, "setAction:", .{sel("openAgentMenu:")});
        send(void, content, "addSubview:", .{button});

        const menu = send(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.string("")}) orelse return false;
        // Folder headings are items switched off; AppKit would switch them on.
        send(void, menu, "setAutoenablesItems:", .{false});
        send(void, menu, "setDelegate:", .{delegate});

        const field = send(Id, objc.alloc("NSTextField"), "initWithFrame:", .{ @as(f64, 0), @as(f64, 0), name_w_pt, @as(f64, 20) }) orelse return false;
        if (control_font) |font| send(void, field, "setFont:", .{font});
        send(void, field, "setBezeled:", .{false});
        send(void, field, "setDrawsBackground:", .{false});
        send(void, field, "setTextColor:", .{systemColor("labelColor")});
        send(void, field, "setPlaceholderString:", .{objc.string("name")});
        const cell = send(Id, field, "cell", .{});
        send(void, cell, "setUsesSingleLineMode:", .{true});
        send(void, cell, "setScrollable:", .{true});
        send(void, field, "setDelegate:", .{delegate});
        send(void, field, "setHidden:", .{true});
        send(void, content, "addSubview:", .{field});

        agent_button = button;
        agent_menu = menu;
        name_field = field;
        hint = makeLabel(content);
        send(void, hint, "setTextColor:", .{systemColor("tertiaryLabelColor")});
        send(void, hint, "setStringValue:", .{objc.string(hint_text)});
        send(void, hint, "sizeToFit", .{});
        text = view;
        panel = p;
        return true;
    }

    /// The panel's background, the view the controls go in. Liquid Glass
    /// where the system has it (macOS 26), the HUD material before that:
    /// either one takes what is behind the panel and follows its appearance.
    fn makeCard(p: Id, h: f64) Id {
        const content = send(Id, objc.alloc("NSView"), "initWithFrame:", .{ @as(f64, 0), @as(f64, 0), width_pt, h }) orelse return null;
        send(void, content, "setAutoresizingMask:", .{@as(usize, 2 | 16)}); // width, height
        if (cls("NSGlassEffectView")) |glass_cls| {
            if (send(Id, send(Id, glass_cls, "alloc", .{}), "init", .{})) |glass| {
                send(void, glass, "setCornerRadius:", .{radius_pt});
                send(void, glass, "setContentView:", .{content});
                send(void, p, "setContentView:", .{glass});
                return content;
            }
        }
        const effect = send(Id, objc.alloc("NSVisualEffectView"), "initWithFrame:", .{ @as(f64, 0), @as(f64, 0), width_pt, h }) orelse return null;
        send(void, effect, "setMaterial:", .{@as(isize, 13)}); // NSVisualEffectMaterialHUDWindow
        send(void, effect, "setBlendingMode:", .{@as(isize, 0)}); // behind the window
        // Active, though Cadre is usually not the active app while it shows.
        send(void, effect, "setState:", .{@as(isize, 1)});
        send(void, effect, "setWantsLayer:", .{true});
        const layer = send(Id, effect, "layer", .{});
        send(void, layer, "setCornerRadius:", .{radius_pt});
        send(void, layer, "setMasksToBounds:", .{true});
        send(void, effect, "addSubview:", .{content});
        send(void, p, "setContentView:", .{effect});
        return content;
    }

    fn systemColor(comptime name: [*:0]const u8) Id {
        return send(Id, cls("NSColor"), name, .{});
    }

    fn sel(name: [*:0]const u8) Id {
        return @ptrCast(objc.runtime.sel_registerName(name));
    }

    /// A line of caption text: a text field with everything turned off.
    fn makeLabel(parent: Id) Id {
        const label = send(Id, objc.alloc("NSTextField"), "initWithFrame:", .{ @as(f64, 0), @as(f64, 0), @as(f64, 10), @as(f64, 10) });
        send(void, label, "setBezeled:", .{false});
        send(void, label, "setDrawsBackground:", .{false});
        send(void, label, "setEditable:", .{false});
        send(void, label, "setSelectable:", .{false});
        if (send(Id, cls("NSFont"), "systemFontOfSize:", .{caption_font_pt})) |font| send(void, label, "setFont:", .{font});
        send(void, parent, "addSubview:", .{label});
        return label;
    }

    fn applyColors(colors: Colors) void {
        send(void, text, "setInsertionPointColor:", .{color(colors.caret)});
        // The material, the system colours, the scroller and the selection in
        // the theme's light or dark, whatever the system is set to (as
        // platform/macos_titlebar.zig does for windows).
        const bg = colors.background;
        const light = @as(u32, bg.r) + @as(u32, bg.g) + @as(u32, bg.b) > 382;
        const name = objc.string(if (light) "NSAppearanceNameAqua" else "NSAppearanceNameDarkAqua");
        send(void, panel, "setAppearance:", .{send(Id, cls("NSAppearance"), "appearanceNamed:", .{name})});
    }

    fn color(rgb: Rgb) Id {
        return send(Id, cls("NSColor"), "colorWithSRGBRed:green:blue:alpha:", .{
            @as(f64, @floatFromInt(rgb.r)) / 255.0,
            @as(f64, @floatFromInt(rgb.g)) / 255.0,
            @as(f64, @floatFromInt(rgb.b)) / 255.0,
            @as(f64, 1.0),
        });
    }

    /// The usable area of the screen the pointer is on.
    fn pointerScreen() Frame {
        const mouse = send(NSPoint, cls("NSEvent"), "mouseLocation", .{});
        const screens = send(Id, cls("NSScreen"), "screens", .{});
        const count = send(usize, screens, "count", .{});
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const screen = send(Id, screens, "objectAtIndex:", .{i});
            const f = send(NSRect, screen, "frame", .{});
            if (mouse.x < f.x or mouse.x >= f.x + f.w or mouse.y < f.y or mouse.y >= f.y + f.h) continue;
            return toFrame(send(NSRect, screen, "visibleFrame", .{}));
        }
        const main = send(Id, cls("NSScreen"), "mainScreen", .{}) orelse return .{ .x = 0, .y = 0, .w = 1440, .h = 900 };
        return toFrame(send(NSRect, main, "visibleFrame", .{}));
    }

    fn toFrame(rect: NSRect) Frame {
        return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
    }

    /// Make the panel as tall as its text needs, from the same bottom edge.
    fn fitHeight() void {
        const layout = send(Id, text, "layoutManager", .{});
        const container = send(Id, text, "textContainer", .{});
        send(void, layout, "ensureLayoutForTextContainer:", .{container});
        const used = send(NSRect, layout, "usedRectForTextContainer:", .{container});
        const frame = send(NSRect, panel, "frame", .{});
        const h = panelHeight(used.h + inset_h_pt * 2);
        if (h == frame.h) return;
        send(void, panel, "setFrame:display:", .{ frame.x, frame.y, frame.w, h, true });
    }

    /// The row under the text: the agent button on the left, a new agent's
    /// name beside it while that is what is picked, and what the keys do on
    /// the right (left out when it doesn't fit).
    fn layoutRow() void {
        const width = send(NSRect, panel, "frame", .{}).w;
        const left = pad_pt + inset_w_pt + line_pad_pt;
        send(void, agent_button, "sizeToFit", .{});
        const fitted = send(NSRect, agent_button, "frame", .{});
        const button_w = @min(fitted.w, picker_max_pt);
        send(void, agent_button, "setFrame:", .{ left, (caption_h_pt - fitted.h) / 2, button_w, fitted.h });
        var x = left + button_w + row_gap_pt;
        if (!send(bool, name_field, "isHidden", .{})) {
            const name_h = send(NSRect, name_field, "frame", .{}).h;
            send(void, name_field, "setFrame:", .{ x, (caption_h_pt - name_h) / 2, name_w_pt, name_h });
            x += name_w_pt + row_gap_pt;
        }
        const hint_size = send(NSRect, hint, "frame", .{});
        const hint_x = width - left - hint_size.w;
        send(void, hint, "setFrameOrigin:", .{ hint_x, (caption_h_pt - hint_size.h) / 2 });
        send(void, hint, "setHidden:", .{hint_x < x + pad_pt});
    }

    /// The agent menu: a new agent first, then the running ones under their
    /// folders' names.
    fn fillMenu(choices: Choices) void {
        send(void, agent_menu, "removeAllItems", .{});
        var buf: [96]u8 = undefined;
        const new_title: []const u8 = std.fmt.bufPrint(&buf, "New agent in {s}\u{2026}", .{choices.place}) catch |err| blk: {
            log.warn("quick entry menu left out the folder: {}", .{err});
            break :blk "New agent\u{2026}";
        };
        addItem(new_title, new_tag, true, 0);
        send(void, agent_menu, "addItem:", .{send(Id, cls("NSMenuItem"), "separatorItem", .{})});
        var folder: ?[]const u8 = null;
        for (choices.agents) |agent| {
            if (folder == null or !eql(folder.?, agent.folder)) {
                addItem(agent.folder, 0, false, 0);
                folder = agent.folder;
            }
            addItem(agent.name, agentTag(agent.id), true, 1);
        }
    }

    /// Make the item tagged `tag` the one picked (a new agent when the menu
    /// has no such item): its checkmark, the button's title, the text's
    /// placeholder, and the name field, shown for a new agent only.
    fn setPicked(tag: isize) void {
        const item = send(Id, agent_menu, "itemWithTag:", .{tag}) orelse send(Id, agent_menu, "itemWithTag:", .{new_tag});
        picked_tag = if (item != null) send(isize, item, "tag", .{}) else new_tag;
        const count = send(isize, agent_menu, "numberOfItems", .{});
        var i: isize = 0;
        while (i < count) : (i += 1) {
            const each = send(Id, agent_menu, "itemAtIndex:", .{i});
            send(void, each, "setState:", .{@as(isize, if (each == item) 1 else 0)});
        }
        const new = picked_tag == new_tag;
        const title = if (new) objc.string("New agent") else send(Id, item, "title", .{});
        send(void, agent_button, "setTitle:", .{title});
        if (has_placeholder) {
            const message = if (new) objc.string("Message a new agent") else send(Id, objc.string("Message "), "stringByAppendingString:", .{title});
            const font = send(Id, cls("NSFont"), "systemFontOfSize:", .{font_pt});
            const keys = [_]Id{ objc.string("NSFont"), objc.string("NSColor") };
            const values = [_]Id{ font, systemColor("placeholderTextColor") };
            const attrs = send(Id, cls("NSDictionary"), "dictionaryWithObjects:forKeys:count:", .{ @as([*]const Id, &values), @as([*]const Id, &keys), @as(usize, 2) });
            const placeholder = send(Id, send(Id, cls("NSAttributedString"), "alloc", .{}), "initWithString:attributes:", .{ message, attrs });
            send(void, text, "setPlaceholderAttributedString:", .{placeholder});
            send(void, placeholder, "release", .{});
            send(void, text, "setNeedsDisplay:", .{true});
        }
        send(void, name_field, "setHidden:", .{!new});
        layoutRow();
    }

    /// The menu over the button, the item picked where the button's title is.
    fn openAgentMenu() void {
        const item = send(Id, agent_menu, "itemWithTag:", .{picked_tag});
        const bounds = send(NSRect, agent_button, "bounds", .{});
        _ = send(bool, agent_menu, "popUpMenuPositioningItem:atLocation:inView:", .{ item, bounds.x, bounds.y + bounds.h, agent_button });
    }

    /// Above the tags of the items that aren't agents (0, and `new_tag`).
    fn agentTag(id: usize) isize {
        return @intCast(id + 1);
    }

    fn addItem(title: []const u8, tag: isize, enabled: bool, indent: isize) void {
        const action: Id = if (enabled) sel("agentPicked:") else null;
        const item = send(Id, objc.alloc("NSMenuItem"), "initWithTitle:action:keyEquivalent:", .{ nsString(title), action, objc.string("") });
        send(void, item, "setTarget:", .{send(Id, agent_button, "target", .{})});
        send(void, item, "setTag:", .{tag});
        send(void, item, "setEnabled:", .{enabled});
        send(void, item, "setIndentationLevel:", .{indent});
        send(void, agent_menu, "addItem:", .{item});
        send(void, item, "release", .{});
    }

    /// An autoreleased NSString of `s`, cut to fit; "?" when `s` isn't text
    /// (AppKit takes no nil title).
    fn nsString(s: []const u8) Id {
        var buf: [96]u8 = undefined;
        var len = @min(s.len, buf.len - 1);
        // Not in the middle of a character.
        while (len > 0 and len < s.len and (s[len] & 0xC0) == 0x80) len -= 1;
        @memcpy(buf[0..len], s[0..len]);
        buf[len] = 0;
        return objc.string(buf[0..len :0].ptr) orelse objc.string("?");
    }

    // Both classes are built at runtime (no Objective-C sources in the build).

    /// NSPanel, except that it may have the keyboard (a borderless window may
    /// not, by default) and that Cmd keys mean an edit or nothing.
    fn panelClass() Id {
        const name = "CadreQuickEntryPanel";
        if (objc.runtime.objc_getClass(name)) |existing| return @ptrCast(existing);
        const new_cls = objc.runtime.objc_allocateClassPair(objc.runtime.objc_getClass("NSPanel"), name, 0) orelse return null;
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("canBecomeKeyWindow"), @ptrCast(&canBecomeKeyWindow), "B@:");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("performKeyEquivalent:"), @ptrCast(&performKeyEquivalent), "B@:@");
        objc.runtime.objc_registerClassPair(new_cls);
        return @ptrCast(new_cls);
    }

    fn canBecomeKeyWindow(_: Id, _: Id) callconv(.c) u8 {
        return 1;
    }

    fn performKeyEquivalent(_: Id, _: Id, event: Id) callconv(.c) u8 {
        const flags = send(usize, event, "modifierFlags", .{});
        if (flags & flag_cmd == 0) return 0;
        const chars = send(?[*:0]const u8, send(Id, event, "charactersIgnoringModifiers", .{}), "UTF8String", .{}) orelse "";
        if (keyEquivalent(std.mem.span(chars), flags & flag_shift != 0)) |edit| perform(edit);
        // Every other Cmd key ends here: Cadre's menu (Quit, Hide, Minimize)
        // is not what a key pressed in this box is meant for.
        return 1;
    }

    /// Straight to the text view, as composer_view.zig does: the responder
    /// chain an Edit menu would use starts from whichever window AppKit
    /// counts as key, which need not be this one.
    fn perform(edit: Edit) void {
        // The name field's editor while a name is being written.
        const editing = send(Id, name_field, "currentEditor", .{}) orelse text;
        switch (edit) {
            .select_all => send(void, editing, "selectAll:", .{@as(Id, null)}),
            .copy => send(void, editing, "copy:", .{@as(Id, null)}),
            .cut => send(void, editing, "cut:", .{@as(Id, null)}),
            .paste => send(void, editing, "paste:", .{@as(Id, null)}),
            .undo, .redo => {
                const undo = send(Id, editing, "undoManager", .{});
                if (edit == .undo) {
                    if (send(bool, undo, "canUndo", .{})) send(void, undo, "undo", .{});
                } else {
                    if (send(bool, undo, "canRedo", .{})) send(void, undo, "redo", .{});
                }
            },
        }
    }

    fn delegateClass() Id {
        const name = "CadreQuickEntryDelegate";
        if (objc.runtime.objc_getClass(name)) |existing| return @ptrCast(existing);
        const new_cls = objc.runtime.objc_allocateClassPair(objc.runtime.objc_getClass("NSObject"), name, 0) orelse return null;
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("textView:doCommandBySelector:"), @ptrCast(&doCommandBySelector), "B@:@:");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("textDidChange:"), @ptrCast(&textDidChange), "v@:@");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("agentPicked:"), @ptrCast(&agentPicked), "v@:@");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("openAgentMenu:"), @ptrCast(&agentButtonClicked), "v@:@");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("control:textView:doCommandBySelector:"), @ptrCast(&nameFieldCommand), "B@:@@:");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("menuWillOpen:"), @ptrCast(&menuWillOpen), "v@:@");
        _ = objc.runtime.class_addMethod(new_cls, objc.runtime.sel_registerName("menuDidClose:"), @ptrCast(&menuDidClose), "v@:@");
        objc.runtime.objc_registerClassPair(new_cls);
        return @ptrCast(new_cls);
    }

    fn doCommandBySelector(_: Id, _: Id, text_view: Id, selector: Id) callconv(.c) u8 {
        const app = send(Id, cls("NSApplication"), "sharedApplication", .{});
        const flags: usize = if (send(Id, app, "currentEvent", .{})) |event| send(usize, event, "modifierFlags", .{}) else 0;
        const name = std.mem.span(objc.runtime.sel_getName(@ptrCast(selector)));
        const has_text = std.mem.trim(u8, written(), " \t\r\n").len > 0;
        switch (command(name, flags & flag_shift != 0, flags & flag_option != 0, has_text)) {
            .pass => return 0,
            .ignore => {},
            .newline => send(void, text_view, "insertNewlineIgnoringFieldEditor:", .{@as(Id, null)}),
            .pick => openAgentMenu(),
            .submit => close(.submit),
            .cancel => close(.cancel),
        }
        return 1;
    }

    fn textDidChange(_: Id, _: Id, _: Id) callconv(.c) void {
        fitHeight();
    }

    fn agentButtonClicked(_: Id, _: Id, _: Id) callconv(.c) void {
        openAgentMenu();
    }

    /// An agent picked in the menu. A new one: its name, selected, to keep or
    /// write over, and Return goes on to the text. Else straight back there.
    fn agentPicked(_: Id, _: Id, item: Id) callconv(.c) void {
        setPicked(send(isize, item, "tag", .{}));
        _ = send(bool, panel, "makeFirstResponder:", .{if (picked_tag == new_tag) name_field else text});
    }

    fn nameFieldCommand(_: Id, _: Id, _: Id, _: Id, selector: Id) callconv(.c) u8 {
        switch (nameCommand(std.mem.span(objc.runtime.sel_getName(@ptrCast(selector))))) {
            .pass => return 0,
            .cancel => close(.cancel),
            .done => _ = send(bool, panel, "makeFirstResponder:", .{text}),
        }
        return 1;
    }

    fn menuWillOpen(_: Id, _: Id, _: Id) callconv(.c) void {
        menu_open = true;
    }

    fn menuDidClose(_: Id, _: Id, _: Id) callconv(.c) void {
        menu_open = false;
    }
};

const testing = std.testing;

test "the panel sits near the bottom of the screen, centred, and grows upward" {
    // A 1440x900 screen with a menu bar on top and a Dock at the bottom.
    const visible = Frame{ .x = 0, .y = 70, .w = 1440, .h = 805 };
    const empty = panelFrame(visible, 0);
    try testing.expectEqual(width_pt, empty.w);
    try testing.expectEqual((1440 - width_pt) / 2, empty.x);
    // Its bottom edge: above the Dock, in the screen's lowest fifth.
    try testing.expect(empty.y > visible.y);
    try testing.expect(empty.y < visible.y + visible.h * 0.2);
    try testing.expectEqual(pad_pt + min_field_pt + caption_h_pt, empty.h);

    // More text: the same bottom edge, a taller panel, up to a limit.
    const some = panelFrame(visible, 120);
    try testing.expectEqual(empty.y, some.y);
    try testing.expectEqual(pad_pt + 120 + caption_h_pt, some.h);
    try testing.expectEqual(pad_pt + max_field_pt + caption_h_pt, panelFrame(visible, 5000).h);
}

test "the panel follows its screen, and fits a narrow one" {
    // A second display to the left of the main one, and lower.
    const left = Frame{ .x = -1920, .y = -200, .w = 1920, .h = 1055 };
    const on_left = panelFrame(left, 0);
    try testing.expect(on_left.x >= left.x and on_left.x + on_left.w <= left.x + left.w);
    try testing.expect(on_left.y >= left.y and on_left.y < left.y + left.h * 0.2);

    const narrow = panelFrame(.{ .x = 0, .y = 0, .w = 500, .h = 800 }, 0);
    try testing.expectEqual(500 - side_margin_pt * 2, narrow.w);
    try testing.expectEqual(side_margin_pt, narrow.x);
}

test "command: Return sends what is written, a modified Return breaks the line, Esc cancels" {
    try testing.expectEqual(Command.submit, command("insertNewline:", false, false, true));
    // Nothing written yet: Return does nothing, and the panel stays.
    try testing.expectEqual(Command.ignore, command("insertNewline:", false, false, false));
    try testing.expectEqual(Command.newline, command("insertNewline:", true, false, true));
    try testing.expectEqual(Command.newline, command("insertNewline:", false, true, false));
    try testing.expectEqual(Command.newline, command("insertLineBreak:", false, false, true));
    try testing.expectEqual(Command.cancel, command("cancelOperation:", false, false, true));
    try testing.expectEqual(Command.cancel, command("cancelOperation:", false, false, false));
    // Editing and moving about are the text view's.
    try testing.expectEqual(Command.pass, command("deleteBackward:", false, false, true));
    try testing.expectEqual(Command.pass, command("moveWordLeft:", false, true, true));
    try testing.expectEqual(Command.pass, command("insertNewlineIgnoringFieldEditor:", false, true, true));
    // Tab is no use in a prompt: it opens the agent menu.
    try testing.expectEqual(Command.pick, command("insertTab:", false, false, true));
    try testing.expectEqual(Command.pick, command("insertBacktab:", true, false, false));
}

test "nameCommand: Return and Tab settle the name, Esc cancels the entry" {
    try testing.expectEqual(NameCommand.done, nameCommand("insertNewline:"));
    try testing.expectEqual(NameCommand.done, nameCommand("insertTab:"));
    try testing.expectEqual(NameCommand.cancel, nameCommand("cancelOperation:"));
    try testing.expectEqual(NameCommand.pass, nameCommand("deleteBackward:"));
}

test "agents are listed by folder, then name, case aside" {
    var agents = [_]Agent{
        .{ .id = 4, .name = "dev", .folder = "kimoyo" },
        .{ .id = 9, .name = "dev", .folder = "cadre" },
        .{ .id = 2, .name = "Brobro-random-2", .folder = "kimoyo" },
        .{ .id = 7, .name = "brobro-random", .folder = "kimoyo" },
        .{ .id = 1, .name = "dev", .folder = "Kimoyo" },
        .{ .id = 3, .name = "dev", .folder = "kimoyo" },
    };
    std.mem.sort(Agent, &agents, {}, agentLessThan);
    const want = [_]usize{ 9, 1, 7, 2, 3, 4 };
    for (want, agents) |id, agent| try testing.expectEqual(id, agent.id);
}

test "agentName keeps what a shell and Dispatch take as a name" {
    var buf: [agent_name_max]u8 = undefined;
    try testing.expectEqualStrings("brobro-random-2", agentName(&buf, "brobro-random-2"));
    try testing.expectEqualStrings("food.log_v2", agentName(&buf, "  food.log_v2\n"));
    // Blanks and anything a shell would read become dashes; none at the ends.
    try testing.expectEqualStrings("my-agent", agentName(&buf, "my agent!"));
    try testing.expectEqualStrings("x--rm--rf", agentName(&buf, "--x; rm -rf"));
    try testing.expectEqualStrings("", agentName(&buf, " ... "));
    try testing.expectEqualStrings("", agentName(&buf, ""));
    try testing.expectEqual(@as(usize, agent_name_max), agentName(&buf, "a" ** 100).len);
}

test "keyEquivalent: the Cmd editing keys, and nothing else" {
    try testing.expectEqual(Edit.paste, keyEquivalent("v", false).?);
    try testing.expectEqual(Edit.copy, keyEquivalent("c", false).?);
    try testing.expectEqual(Edit.cut, keyEquivalent("x", false).?);
    try testing.expectEqual(Edit.select_all, keyEquivalent("a", false).?);
    try testing.expectEqual(Edit.undo, keyEquivalent("z", false).?);
    // With Shift the key comes through as a capital.
    try testing.expectEqual(Edit.redo, keyEquivalent("Z", true).?);
    try testing.expect(keyEquivalent("q", false) == null);
    try testing.expect(keyEquivalent("w", false) == null);
    try testing.expect(keyEquivalent("", false) == null);
    try testing.expect(keyEquivalent("\u{00E9}", false) == null);
}
