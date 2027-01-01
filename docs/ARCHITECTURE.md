# Architecture

## System Overview

Cadre is a **single-process, layered desktop application** built in Zig that functions as a grid-based terminal multiplexer optimized for multi-agent AI coding workflows. It follows a five-layer architecture: a thin entrypoint delegates to an application runtime that owns the frame loop, platform abstraction (SDL3), session management (PTY + ghostty-vt terminal emulation), scene rendering, and a component-based UI overlay system. The UI and terminal loop run on the main thread; background threads are used only for bounded auxiliary work (notification socket listener, local control socket listener, and quit-time agent-teardown worker). The frame loop uses a wakeable wait model: active work continues at the normal frame cadence, while idle frames block in SDL until either a wake-worthy event arrives or the next idle deadline expires. The application uses an action-queue pattern for UI-to-app mutations, request queues for external socket inputs, epoch-based cache invalidation for efficient rendering, and a vtable-based component registry for extensible UI overlays. Renderer cache entries are reused for both grid tiles and the steady-state full-screen terminal view; overlays remain live unless an effect needs them baked into the cached texture.

## Component Diagram

```mermaid
graph TD
    subgraph Entrypoint
        MAIN["main.zig"]
        MCP["mcp/main.zig<br/><i>cadre-mcp stdio MCP helper</i>"]
    end

    subgraph Application Layer
        RT["app/runtime.zig<br/><i>App (process state) + Window (per-window state), frame loop</i>"]
        CTRL["app/control.zig<br/><i>Local control socket, spawn request schema</i>"]
        APP_MODS["app_state, layout, ui_host,<br/>grid_nav, grid_layout, input_keys,<br/>input_text, terminal_actions, worktree"]
    end

    subgraph Platform Layer
        SDL["platform/sdl.zig<br/><i>PlatformCore (SDL init) + PlatformWindow (window, renderer, HiDPI)</i>"]
        IM["input/mapper.zig<br/><i>Keycodes to VT sequences</i>"]
        CZIG["c.zig<br/><i>C FFI re-exports</i>"]
    end

    subgraph Session Layer
        SS["session/state.zig<br/><i>PTY, ghostty-vt, process watcher</i>"]
        SN["session/notify.zig<br/><i>Background socket thread</i>"]
        SESSION_MODS["shell, pty, vt_stream, cwd"]
    end

    subgraph Rendering Layer
        REN["render/renderer.zig<br/><i>Terminals, name bars, animations</i>"]
        FONT["font.zig + font_cache.zig<br/><i>HarfBuzz shaping, glyph LRU</i>"]
        GFX["gfx/*<br/><i>Box drawing, primitives</i>"]
    end

    subgraph UI Overlay Layer
        UR["ui/root.zig<br/><i>Component registry, z-index dispatch</i>"]
        UI_CORE["component.zig, types.zig,<br/>session_view_state, first_frame_guard"]
        COMPONENTS["ui/components/*<br/><i>16+ overlay and widget implementations</i>"]
    end

    subgraph Shared Utilities
        SHARED["geom, colors, dpi, config,<br/>logging, url_matcher, metrics, os/open"]
    end

    MAIN --> RT
    MCP --> CTRL
    RT --> APP_MODS
    RT --> CTRL
    RT --> SDL
    RT --> SS
    RT --> REN
    RT --> UR
    SS --> SESSION_MODS
    SN -.->|"thread-safe queue"| RT
    CTRL -.->|"thread-safe queue"| RT
    REN --> FONT
    REN --> GFX
    UR --> UI_CORE
    COMPONENTS --> UI_CORE
    IM --> CZIG
    SDL --> CZIG
    REN --> CZIG
```

## Dependency Rules

Dependencies flow strictly downward through the layer stack. No upward or lateral dependencies between peer layers except through the Application layer.

```
Entrypoint
    |
    v
Application Layer  (app/runtime.zig orchestrates everything below)
    |
    +-----------+-----------+-----------+
    |           |           |           |
    v           v           v           v
Platform    Session    Rendering    UI Overlay
    |                     |           |
    v                     v           v
              Shared Utilities
```

**Invariants:**
- Session, Rendering, and UI Overlay layers never import from each other directly. All cross-layer communication flows through the Application layer or shared types.
- UI components communicate with the application exclusively via the `UiAction` queue (never direct state mutation).
- Background threads are intentionally limited to three cases: the notification socket listener (`session/notify.zig`), the local control socket listener (`app/control.zig`), and a quit-time agent-teardown worker in `app/runtime.zig`. They communicate completion/state back to the main thread through thread-safe primitives. The notification and control listeners also post a custom SDL wake event after queueing work so the idle frame loop breaks out of `SDL_WaitEventTimeout(...)` promptly.
- Shutdown order is UI-first for teardown dependencies: `UiRoot.deinit()` runs before session teardown so components that reference sessions are released while session memory is still valid.
- Runtime state is split in `app/runtime.zig` between `App` (process-wide: config, persistence, theme, notify/control queues and threads, font caches, the xev loop, quit teardown, `PlatformCore`) and `Window` (per-window: `PlatformWindow` = SDL window + renderer, the fonts and render cache bound to that renderer, the grid, the session slots, the `UiRoot` and its components, animation and input state). `App` lives on `run()`'s stack and the listener threads wake it through `&app.core`; `Window` is heap-allocated and never moved because UI components keep raw pointers into it. `App.windows` holds N windows (⌘N opens one, ⌘⇧W / the close button closes one, the last window quits). `SessionState`s live in the app-wide `App.pool` with pool-unique `persist_index` values (the tmux name and `CADRE_SESSION_ID`), so two windows never share a tmux session; each window only holds a `[max_terminals]` pointer array into the pool, and pool entries are freed at exit only, because an armed xev exit watcher keeps a raw pointer to its session. Events are routed by window id (`eventWindowId` + `App.dispatchEvent`): windowless events (QUIT) go to the last-focused window, `KEYMAP_CHANGED` is app-level, and events for a window that no longer exists are dropped. The frame loop runs one xev tick and one notify/control drain, then pumps, updates and renders every window; only the focused window keeps vsync. Notifications are routed to the window owning the persist index; control spawns target the focused window (the response carries `window_index`); persistence writes one flat terminal list grouped by window plus `[[windows]]` geometry entries. Closing a non-last window despawns its terminals (killing their tmux sessions, like ⌘W) after an optional confirm, then destroys the window at the end of the frame. Moving a terminal between windows (`App.moveSession`, reached via ⌘⇧P / `UiAction.MoveSessionToNewWindow`, which opens a window with an empty slot 0 and moves into it in the same frame step, or `UiAction.MoveSessionToWindow`, applied by `App.applyPendingMove` after every window's action drain) swaps the `*SessionState` pointer between the two slot arrays (`transferSlot`): the PTY, shell, ghostty terminal, `persist_index`/tmux name, agent metadata, cwd and any armed exit watcher travel with the pointer, and the target's never-spawned placeholder fills the vacated source slot. Only status badges cross windows (`carryViewState`: status, claude_seen, attention, hosting); scroll, selection, hover and wave state reset. Renderer-bound state is destroyed on the source side while its renderer is alive (the render-cache texture via `dropCacheEntry`, the scrollbar caches via `SessionViewState.reset`) and rebuilt lazily by the target. The source then runs the same grid contraction as a close (`Window.reflowAfterRemoval`, shared with `despawnSessionAtIndex`); the target compacts and resizes like a reveal and the moved pane gets focus.
- `Window.create` uses `errdefer` for each resource and `Window.destroy` tears down in the fixed order UI -> sessions -> fonts -> text input -> renderer/window -> grid, so `UiRoot` is released exactly once on both the error and the normal path.
- Runtime persistence is updated during the frame loop when runtime state changes (cwd changes, terminal spawn/despawn, window move/resize, font size changes), and finalization is explicit at the end of `app/runtime.zig`: final save and deinit `Persistence` before deferred subsystem teardown begins.
- Font reload paths are transactional: acquire both replacement fonts first, then swap and destroy old fonts, so a partial reload failure cannot leave deinit hooks pointing at already-freed font resources.
- Window-resize scale handling follows a single ordered path (`reload-if-needed`, then `resize`) to keep behavior consistent between changed-scale and unchanged-scale events.
- Terminal resizes use Ghostty's minimal flow: a single `ioctl(master, TIOCSWINSZ)` on the PTY master, which the kernel pairs with a SIGWINCH to the foreground process group of the slave's controlling terminal. Each session is sized independently. The focused session in `.Full`/`.Expanding`/`.Collapsing` mode (and additionally the previous session during a panning transition) is sized to the full-window cell count; every other session is sized to its own grid tile (`Sizes.grid(i)`: the tile from `GridLines`, in the grid font's cell; sessions parked off the grid get an even tile's size). Grid↔full view toggle therefore reflows exactly one session — the one the user actually zoomed — instead of every session in the workspace. Window resize, font size change, and grid layout change all flow through the same per-session dispatch (`fullSetForMode` in `app/runtime.zig`, `applyTerminalResize` with `Sizes`/`FullSet` in `app/layout.zig`). Grid sizing accounts for the user's grid font scale and the reserved CWD-bar space when computing tile cell count. Grid-view text is rasterized by a second, non-owning `Font` opened from `shared_font_cache` at the grid's native cell size (`layout.gridFontSize`, rebuilt before render when the size or cache generation changes) and rendered near scale 1.0, so small grid text stays crisp instead of being GPU-downscaled from the base font. While DEC mode 2026 (`\e[?2026h`) is active for a session, the renderer reuses the last cached texture for that session via `synchronizedOutputHoldsCache` in `render/renderer.zig` instead of refreshing from the in-progress vt model, so reflows from agents like Codex appear as one atomic frame change rather than a top-to-bottom rescroll. The hold is dropped when the cached composition mismatches the requested one (an overlay or wave needs to bake into the next frame) or when the app sends the closing `\e[?2026l`; the next frame after the close refreshes once and snaps to the final state. A timeout-based safety net in `session/state.zig` force-clears the mode if a session leaves `\e[?2026h` set without ever closing it.
- Shared Utilities (`geom`, `colors`, `dpi`, `config`, `logging`, `metrics`, etc.) may be imported by any layer but never import from layers above them.
- **Exception:** `app/*` modules may import `c.zig` directly for SDL type definitions used in input handling. This is a pragmatic shortcut for FFI constants, not a general license to depend on the Platform layer.

## Rules for New Code

These patterns are mandatory for all new code. They are derived from the architectural decisions (see ADRs below) and exist to prevent the most common structural violations.

1. **UI components use the vtable interface and communicate via UiAction queue.** Never mutate application state directly from a UI component. Push a `UiAction` to the queue; the main loop drains it after all component updates complete. (See ADR-003.)

2. **Render invalidation uses epoch comparison.** When terminal content changes, increment `render_epoch` on the `SessionState`. The renderer checks whether `presented_epoch` no longer matches `render_epoch` to know whether a session needs to be redrawn this frame, and cached session textures refresh when their stored epoch, overlay composition, or grid/full render mode no longer matches the requested render. This applies to both grid tiles and the steady-state full-screen terminal view. Never force a full re-render. (See ADR-004.)

3. **Blocking I/O goes on a background thread with a thread-safe queue.** The frame loop must never block. Any new external I/O source must follow the notification/control socket pattern: background thread + queue + main-loop drain. (See ADR-009.)

4. **Config vs. persistence separation.** User-editable preferences go in `config.toml`. Auto-managed runtime state (window position, recent folders, terminal cwds) goes in `persistence.toml`. Never mix them. (See ADR-010.)

5. **Use FirstFrameGuard for visibility transitions.** When a UI component moves to a visible state (modal opens, toast appears), call `markTransition()` and return `guard.wantsFrame()` from the component's `wantsFrame` method to bypass idle throttling. (See ADR-012.)

## Where to Put New Code

| I need to...                        | Put it in...                              |
|-------------------------------------|-------------------------------------------|
| Add a new UI element (overlay, dialog, widget) | `ui/components/`, implement `UiComponent` vtable, register in `UiRoot` |
| Add a new keyboard shortcut         | `ui/components/global_shortcuts.zig`      |
| Add terminal behavior or PTY logic  | `session/`                                |
| Add a rendering primitive           | `gfx/`                                    |
| Add a new config option             | `config.zig` + `config.toml` docs         |
| Add or change file logging behavior | `logging.zig` + `main.zig` (`std_options.logFn`) + `config.zig` |
| Add a new persisted runtime value   | `config.zig` (persistence section) + `persistence.toml` docs |
| Add cross-layer shared types        | Shared Utilities (`geom.zig`, `colors.zig`, etc.) |
| Add a new UiAction                  | `ui/types.zig` (tagged union) + handler in `app/runtime.zig` |
| Add notification-only external tool integration | `session/notify.zig` (extend notification protocol) |
| Add external control of app state   | `app/control.zig` + a runtime drain handler in `app/runtime.zig` |

## Data Flow

### Frame Loop (per frame, ~16ms active / ~50ms idle)

```
                    +--------------------------------------+
                    | Optional SDL_WaitEventTimeout()      |
                    | (idle only; returns early on wake)   |
                    +------------------+-------------------+
                                       | event or timeout
                                       v
                    +--------------------------------------+
                    |          SDL Event Queue              |
                    +------------------+-------------------+
                                       | drain
                                       v
                    +--------------------------------------+
                    |   Scale to render coordinates         |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   Build UiHost snapshot               |
                    |   (window size, grid, theme, etc.)    |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   ui.handleEvent()                    |
                    |   (topmost z-index first)             |
                    |   consumed? --- yes --> skip app logic|
                    +------------------+-------------------+
                                       | no
                                       v
                    +--------------------------------------+
                    |   App event switch                    |
                    |   (shortcuts, terminal input, resize) |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   xev loop iteration                  |
                    |   (async process exit detection)      |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   Drain session output -> ghostty-vt  |
                    |   Drain notification queue             |
                    |   (socket thread can post wake event) |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   ui.update() + drain UiAction queue  |
                    |   (UI->app mutations applied here)    |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   Advance animation state             |
                    +------------------+-------------------+
                                       |
                                       v
                    +--------------------------------------+
                    |   renderer.render() -> scene          |
                    |   ui.render()       -> overlays       |
                    |   SDL_RenderPresent()                 |
                    +--------------------------------------+
```

### Terminal Output Path

```
Shell process
    | writes to PTY
    v
session.output_buf (kernel buffer -> userspace read)
    | processBytes()
    v
vt_stream.zig -> ghostty-vt parser
    | state machine updates
    v
Terminal cell buffer (content, attributes, colors)
    | session.render_epoch += 1
    v
Renderer cache dirty check (presented_epoch < render_epoch?)
    | yes -> re-render
    v
font.zig -> HarfBuzz shaping -> glyph textures
    |
    v
SDL_RenderTexture() -> frame presented
```

### Reader Mode Content Path

```
Focused terminal session
    | dump scrollback + viewport
    v
app/terminal_history.extractSessionText()
    | ANSI escape stripping
    v
Raw UTF-8 terminal history text
    | markdown parse
    v
ui/components/markdown_parser.DisplayBlock[]
    | line layout + wrapping
    v
ui/components/markdown_renderer.RenderLine[]
    | render as SDL text runs in centered reader column
    v
Reader overlay (live updates + search)
```

### Story Content Path

```
Story file notification (Unix socket)
    | session/notify.zig delivers path
    v
story_overlay.zig reads file from disk
    | markdown parse (story mode)
    v
ui/components/markdown_parser.parseStory()
    | story-diff blocks, anchors, code refs, prose
    v
ui/components/markdown_parser.DisplayBlock[]
    | line layout + wrapping
    v
ui/components/markdown_renderer.buildLines()
    | RenderLine[] with story-specific kinds
    v
Story overlay (on-the-fly font rendering, anchor badges, bezier arrows, search, clickable links)
```

### Terminal Input Path

```
Physical keyboard
    |
    v
SDL_EVENT_KEY_DOWN / SDL_EVENT_TEXT_INPUT
    | scaled to render coordinates
    v
UiRoot.handleEvent() (components by z-index)
    | not consumed
    v
App event switch -> shortcut detection
    | not a shortcut
    v
input/mapper.zig -> encodeKey() -> VT escape sequence bytes
    |
    v
session.pending_write buffer
    | next frame
    v
PTY write() -> shell process stdin
```

### Composer Input Path

```
Claude title on the pane (OSC 2 "<glyph> <name>")
    | SessionState.claude_title_live -> SessionUiInfo.claude_live
    | (or claude_fg_live: a claude process in the focused pane's foreground,
    |  for panes attached to a background session, which set no title)
    v
ui_host.makeUiHost -> prompt_box.find(each live Claude pane) -> SessionUiInfo.prompt_box
    | (Claude's own input box on the screen: rule / "❯" rows / rule; null while
    |  a dialog has its place or the pane is scrolled back)
    v
ComposerComponent.update (nothing covering it) -> place()
    | Input box found (full view, or the focused grid tile): surfaceOf() lays
    |   the pane's rows out as the renderer draws them, and the NSTextView goes
    |   exactly on the box's text rows (inlineRect), in the pane's font on its
    |   row grid (ComposerView.setStyle .terminal); the PTY keeps all its rows.
    |   A taller draft grows upward: promptLiftNow() -> renderer.liftPromptRows
    |   moves the box's top rule and "❯" up as pixels of the pane's texture.
    |   Other tiles' drafts are written on their own prompt rows.
    | No input box: hidden (keys reach Claude's dialog), unless none was ever
    |   found this run -> docked after 3 s (fallbackDock): SetComposerHeight
    |   in full view, a strip on every Claude tile (gridReservePx) in the grid.
    | The toggle on the rule under the input box (a pencil, or ">_" while off)
    |   sets user_hidden and slides the box off the bottom of its pane or back
    |   (slideFraction). Left of it the terminal's mic (micRect, when
    |   UiHost.voice_on is known) emits UiAction.ToggleTerminalVoice ->
    |   voice_switch.setTerminal; the voice pill's ToggleVoice -> App.toggleVoice
    |   -> voice_switch.set. App.pollVoice reads ~/.claude/tts/off, muted/<N> and unmuted/<N>
    |   once a second into UiHost.voice_on and SessionState.voice.
    | shows the NSTextView, SDL_StopTextInput, makeFirstResponder(text view)
    v
Key press (NSEvent)
    | SDL sees it first (KEY_DOWN only, text input is off) -> UiRoot -> ComposerComponent
    |   historyKey (plain Up/Down): Up on the empty box, or either on a recalled prompt ->
    |                 Claude's prompt history (app/prompt_history: ~/.claude/history.jsonl by
    |                 SessionUiInfo.claude_session) walked in the box; otherwise -> on
    |   routeKeyDown: composer -> consumed (the text view edits; Cmd+C/X/V/A/Z performed explicitly)
    |                 terminal -> not consumed -> normal runtime key path to the PTY
    |                 submit   -> UiAction.ComposerSubmit
    | then AppKit delivers it to the text view; its delegate (commandAction) drops
    | the editing command for keys that went to the terminal
    v
ComposerSubmit -> SessionState.agentInForeground (tmux pane tty -> ps: an agent in the
    | foreground group?) -> no: keep the text as the pane's draft, hide the box, toast
    v yes/unknown
terminal_actions.pasteText (bracketed paste) + Return -> PTY
```

Clicks on the box never reach SDL (AppKit hit-tests them to the text view), so
the delegate's selection-change callback stops SDL text input immediately; a
click on the terminal (an SDL mouse-down) hands the keyboard back via
`SDL_StartTextInput`.

#### Working notes

- In full view and on the focused grid tile the composer sits on Claude Code's own input box, which `app/prompt_box.zig` finds by its look on the screen: a rule row, rows starting with "❯", a rule row (`SessionUiInfo.prompt_box`, for every pane where Claude is live). `composer.surfaceOf` must lay a pane's rows out exactly as `renderer.renderSessionContent` draws them (`pane_frame.contentOf`, the grid font's cell), or the box lands off the prompt row. The terminal's rules, prompt mark and status lines stay the terminal's own; only the text area is the native view, and `renderer.liftPromptRows` moves the top rule and mark up when a draft grows. If a Claude Code release draws its prompt differently the box is never found and the composer falls back to docking under the terminal, with a strip on every Claude tile (`ComposerComponent.fallbackDock`): fix `classify`/`locate` and their fixtures, not the fallback. No box on screen is normal while a dialog is up, so the composer hides then and keys must reach the terminal. The box is opaque, so it must never sit over text in Claude's own input unasked: `PromptBox.typed` (default-coloured, undimmed text right of the mark, or a second row) makes the composer step aside (`ComposerComponent.off`) until that input is empty. Stepping aside gives the keyboard to the terminal at once, and coming back must ask for it again (`came_back`): a box that hides and shows again is focused by the show, but one that comes back mid-slide never hid, which is the usual case for text that is in Claude's input for a moment only (a quick entry's paste, sent at once). Keys routed to the terminal from an empty box put text there: plain ↑ from an empty box is the box's own history (`ComposerComponent.historyKey`, from Claude's `~/.claude/history.jsonl` via `app/prompt_history.zig`, keyed by `SessionUiInfo.claude_session`; ↑/↓ then walk it while the box shows a recalled prompt unedited), and only with nothing on record does ↑ reach Claude, which recalls into its own input. Attached images are the exception: an input holding only Claude's `[Image #N]` tokens is not `typed` but has a `PromptBox.lead` (their cells), and the box starts right of them (`inlineRect`, `PromptLift.lead`); if a Claude Code release words the token differently the composer just steps aside again, so fix `prompt_box.imageLead`. Claude Code's footer list (its background agents, "Enter to view · x to stop") takes Claude's keyboard on ↓/← from an empty input, which the composer passes through; a paste and Return sent then are dropped or drive that list, so `PromptBox.away` (Claude's `❯` starting a row under the box) makes the composer step aside, and the toggle can't override it. While Claude takes a pasted image in, it folds its status lines into one "Pasting…" row, which drops its input box a row and brings it back; `ComposerComponent.steady` holds the box still through that (`PromptBox.drop`, set by the composer only), and `renderer.liftPromptRows` draws the terminal's rows around it as if the input hadn't moved.

### Quick Entry Path

On when `[quick_entry] directory` is set (macOS, Apple silicon).

```
Option, pressed twice, in any app
    | NSEvent flagsChanged: the global monitor while another app has the
    | keyboard, the local monitor while Cadre or its panel does (main thread)
    v
platform/macos_hotkey.zig: DoubleTap.feed
    | two presses of Option alone, each short, close together, and no other
    | key down since the first (CGEventSourceSecondsSinceLastEventType)
    | -> pending flag + SDL wake event
    v
runtime main loop: hotkey.take() -> App.openQuickEntry
    | (Cadre is NOT brought forward)
    | lists every terminal an agent has named (SessionState.title), in any
    |   window, by folder then name (quick_panel.agentLessThan)
    | defaultQuickAgent: the agent the last entry went to (App.quick_last),
    |   else the one named "brobro-random", if it still runs (agentInForeground)
    |   -> that terminal's window; Window.quick = { its id, reused }
    | freeAgentName: what a new agent would be called ("brobro-random", or
    |   "-2", "-3", ... while a terminal's agent already goes by it)
    | quick_panel.show(choices): a non-activating NSPanel near the bottom of
    |   the screen the pointer is on, the keyboard in its NSTextView, the app
    |   underneath still the active one; under the text an NSPopUpButton on
    |   the agent picked (Tab opens it) and, for "New agent", a name field
    | no agent to start on: Window.startQuickAgent in the window last used,
    |   last free slot: resume_cmd = "claude --name <name>", hidden = true,
    |   ensureSpawnedFresh([quick_entry] directory), compactSessions
    |   (parked off-grid like a Cmd+J terminal: no tile moves, no PTY resizes)
    |   Window.quick = { session id }
    v
Window.tickQuickEntry (each frame while Window.quick is set)
    | prompt_box.onScreen(that terminal) held for quick_entry_settle_ms
    v
Return / Esc in the panel (the text view's delegate: orderOut, pending event,
    | SDL wake event) -> main loop: quick_panel.take() -> App.handleQuickPanel
    | submit carries the text and a Target: a running agent's terminal, or a
    |   new agent's name as written
    | App.quickEntryFor: the entry the panel came up for, if that is still the
    |   pick. Otherwise that one is cancelled (a Claude started ahead is
    |   closed) and Window.quick is set in the picked agent's window (reused),
    |   or startQuickAgent runs under the name written (quick_panel.agentName
    |   keeps what is safe in a shell command; freeAgentName numbers a taken one)
    v
submit: Window.submitQuickEntry                cancel: Window.cancelQuickEntry
    | Chrome in front and Cadre Dispatch           |
    |   installed (hotkey.dispatchable): only      |
    |   Window.quick.dispatch = true; the terminal |
    |   stays hidden, Cadre behind. Once the text  |
    |   is sent (Claude up and named, which        |
    |   Dispatch looks agents up by):              |
    |   hotkey.handToDispatch, on a thread:        |
    |   `host.sh --open <persist_index>`; exit 2   |
    |   (no panel on the front tab) ->             |
    |   Control+Shift+D posted to Chrome's pid     |
    |   (Dispatch's _execute_action shortcut)      |
    | otherwise:                                   |
    | App.openQuickEntryWindow: moveSession into   | closeQuickEntryTerminal: despawn,
    |   a new window of its own; Window.quick      |   hidden = false, compactSessions
    |   moves with it (at max_windows: revealInGrid| (the app underneath never lost its
    |   + showFull in the source window instead)   |  place: nothing to hand back)
    | hotkey.bringForward (unhide, activate)
    | text kept in Window.quick until ready,
    |   then, to a terminal started for it only,
    |   "/brobro random " typed (a long paste folds into
    |   "[Pasted text #N]", which hides a command),
    |   terminal_actions.pasteText + Return (the
    |   composer's Enter). A reused terminal that
    |   is visible gets showFull, not a move.
```

The panel is the one piece of UI outside every window's `UiRoot`: it is a
native window of its own, not part of any SDL window, so there is no host to
route it through. It reaches the app the way the control socket does, through
an event the frame loop polls (`quick_panel.take`). What is typed in it never
reaches a terminal: while a window SDL doesn't know has the keyboard, SDL's
key events carry window id 0 and `App.dispatchEvent` drops them, and
`quick_panel.swallowsKey` also drops every keyboard event while the panel is
up, plus the key-up of the Esc that closed it (SDL can report that one against
the Cadre window that got the keyboard back, and the runtime sends a bare Esc
key-up to the shell).

The terminal is closed directly rather than through `despawnSessionAtIndex`: it
was never one of the user's, so there is nothing for Cmd+Shift+T to reopen and
no grid to reflow. `SessionState.despawn` leaves `hidden` set, so the cancel
path clears it, or the next terminal spawned in that slot would be born hidden.
A second shortcut while a text is still waiting for its Claude (one that never
started, say) moves that text to its terminal's composer draft
(`Window.shelveQuickEntry`) and starts over. Readiness uses
`prompt_box.onScreen`, not `find`: a Claude that has only just started can draw
its input box at the top of a tall screen, above the rows `find` looks at.

### Grid Lines Path

Every grid tile's rect comes from one place: `GridLines` (`app/grid_layout.zig`),
the window's column and row line positions in render pixels (`tileRect(i)`,
`tileAt(x, y)`). Nothing computes `render / cols` itself: the renderer, the
runtime (expand/collapse rects, hover, drop slots), the PTY sizes
(`layout.Sizes.grid(i)`) and every UI component (`UiHost.lines`) read the same
lines, so a tile is drawn, hit-tested and sized identically. `GridLayout` keeps
the lines as fractions per grid shape (`setShape` switches shape and brings
that shape's lines back; a shape shown for the first time takes the previous
shape's column lines when the column count matches, rows likewise, else even
lines). Even lines reproduce the old `render / cols` tiles exactly; the far
lines stay at a whole multiple of the even tile size.

```
GridDividerComponent (z 50: above the tiles' mouse handling, under overlays)
    | press in a line's band (lineAt): drag; double-click: UiAction.ResetGridLines
    | (also the ⊞ pill in the top-right strip, PillGroupComponent)
    | motion: UiAction.MoveGridLine{axis, line, px}; release: same with done
    v
runtime: GridLayout.moveLine (clamped so every tile keeps minTilePx:
    |    a few columns/rows of the grid font) -> kept_version bumps
    | update(): applyTerminalLayoutIfSizeChanged resizes each PTY to its tile,
    |   at most every grid_line_resize_ms while grid_line_drag, at once on done
    v
App.syncWindowGridLines (never mid-drag): ShapeSplits.format per kept shape
    -> persistence [[windows]] grid_lines -> saved; Window.create restores them
       (GridLayout.restoreShapes)
```

Inside a line's band the divider consumes the press, so the tile's
hold-to-reorder, drag-out, selection and click-to-focus never start; motion
while another drag holds the button passes over the lines untouched. The
resize cursor is SDL's; `SessionInteractionComponent.updateCursor` re-sets its
own cursor when `SDL_GetCursor` shows someone else changed it.

### Grid Drag-Reorder Path

Press-and-hold a grid tile (220ms, <6px travel) to start a reorder drag;
moving early demotes the press to the normal text-selection drag. The gesture
lives in `SessionInteractionComponent` and commits **live**: each time the
cursor crosses into another visible tile (past a thin edge dead band), the
component emits one `UiAction.ReorderGridSessions{from, to}` springboard move
(no permutation payload, no preview/commit split).

```
SessionInteractionComponent (hold -> .active, edge dead-band hysteresis)
    | UiAction.ReorderGridSessions{from, to}   (one per re-slot, validated live)
    v
runtime: springboardOrder() -> applyReorder()
    |  renumbers order_seq from a fresh mintOrderSeqBlock range,
    |  then delegates the physical permutation to compactSessions()
    |  (views/render_cache lockstep + focus remap by id); persistence_dirty
    v
GridLayout.startResizeWithDuration(reorder_duration_ms)
    |  same-dims "resize": tiles slide to their new cells; start rects are
    |  seeded from the DRAWN mid-flight rects so rapid re-slots retarget
    |  smoothly; anim_state.mode = .GridResizing until the slide completes
```

Key invariants: `order_seq` (formerly `spawn_seq`) is the single display-order
key — a reorder renumbers it and lets `compactSessions` do the moving; nothing
permutes `sessions`/`views`/`render_cache` directly. A pane that lands in a
tile of another size (moved grid lines) is resized by the next frame's layout
pass. Persistence needs no
new field: the entry writer records physical array order, and restore replays
it. The gesture treats `.Grid` and `.GridResizing` as the same view (every
committed re-slot flips the mode for its own slide). Escape re-slots the tile
back to its origin; reveal of a hidden terminal mints a fresh `order_seq` so
it lands at the end of the grid.

**Cross-window branch.** SDL keeps the pressed button captured, so the source
window still gets motion/up events past its edge. Motion outside the render
area never re-slots (the edge clamp would snap the tile to the last
column/row). Release outside emits `UiAction.DragSessionOut{idx, origin,
screen_x, screen_y}` (global pointer from `SDL_GetGlobalMouseState`), which
the window's drain only parks on `App.pending_drag_out`; `App.applyPendingDragOut`
runs after every window's drain (two windows mutate):

```
windowAtPoint(screen) -> pickWindowAtPoint(rects, last_focused)
    | another window:  App.moveSession(src, idx, dst)
    |                  -> dropSlotForPoint(dst geometry) -> dst.reorderVisible(landed, slot)
    |                  -> src with no spawned terminals left: closing_window = src
    |                  (target full: toast "Window is full" + springboard back to origin)
    | empty screen:    pending_new_window{x,y = drop - 24pt, move_from = src/idx}
    |                  (lone visible tile: toast "Already its own window" + springboard back)
    v
```

While a drag is active, `App.updateDropHints` resolves the window under the
global pointer each frame and sets `drop_hint` on that window's
`SessionInteractionComponent`, which draws the lift-cue outline on the slot
(never on the source, which draws its own). A window focus-loss mid-drag no
longer ends the gesture while the left button is still held globally, since
the release will arrive in a sibling window.

### External Notification Path

```
External tool (Claude Code, Codex, Gemini)
    | JSON over Unix socket
    v
session/notify.zig (background thread)
    | parse {"session": N, "state": "awaiting_approval"}
    | or    {"session": N, "type": "story", "path": "/abs/path"}
    v
NotificationQueue (thread-safe)
    | main loop drains each frame
    v
Status notifications -> SessionStatus updated (idle -> awaiting_approval)
Story notifications  -> StoryOverlay opens with file content
    |
    v
Renderer draws the name bar's state box and tint / story overlay
```

Status semantics: `awaiting_approval` ("needs you") and `done` are sticky
attention cues — no hook event fires when an agent exits, so they persist until
either a newer status arrives or the user focuses/reveals the terminal, which
acknowledges both back to `idle` (`SessionViewState.acknowledgeAttention`).
The Claude Notification hook is installed in stdin mode (`cadre notify`),
which maps only `permission_prompt` / `agent_needs_input` / `elicitation_dialog`
payloads to `awaiting_approval` and ignores the rest (`idle_prompt`,
`auth_success`, ...), so an idle session is never flagged as needing the user.

#### Working notes

- Quick entry (double-tap Option from any app; on when `[quick_entry] directory` is set): `platform/macos_hotkey.zig` (the monitors and `DoubleTap`), `platform/macos_quick_panel.zig` (the box: a floating non-activating NSPanel near the bottom of the pointer's screen, NOT part of any SDL window or `UiRoot`; it reports Return/Esc through `quick_panel.take`, polled by the frame loop), `App.openQuickEntry` / `handleQuickPanel` / `quickEntryFor` and `Window.startQuickAgent` / `tickQuickEntry` / `submitQuickEntry` / `cancelQuickEntry` in `app/runtime.zig` (`Window.quick`). Cadre is not brought forward until the text is sent. Its Claude boots in a terminal spawned HIDDEN (parked off-grid like Cmd+J), so no tile moves and no PTY resizes until Return moves it into a window of its own (`App.openQuickEntryWindow`, the drag-out path; `Window.quick` moves with it; at `max_windows` it is revealed in the grid instead); the panel has a menu of where the entry goes (a borderless button that pops up an `NSMenu`, also opened by Tab from the text, plus a name field shown for "New agent"): `App.openQuickEntry` lists every terminal an agent has named, in any window (the hidden switcher's and Dispatch's order, `quick_panel.agentLessThan`; by `SessionState.title` alone, not `claude_title_live`, which an attach pane never has), and starts on `defaultQuickAgent`: the last entry's agent (`App.quick_last`, in memory only), else the one named `brobro-random`, if `agentInForeground` (the name outlives a Claude that exited). An entry for a running agent is `reused` (Esc leaves it, a visible one gets `showFull` instead of a window move, no skill typed). With none to start on, `Window.startQuickAgent` starts `claude --name brobro-random` at once (`freeAgentName` numbers a taken name: `-2`, `-3`, across every folder and case aside, since Dispatch tells a folder's agents apart by name alone) through `resume_cmd` (run by the shell's rc), never typed into the PTY. The pick comes back with Return (`quick_panel.Target`), and `App.quickEntryFor` moves the entry when it isn't the one the panel came up for: the Claude started ahead is closed, and another agent's window takes `Window.quick`, or a new Claude is started under the name written (`quick_panel.agentName` keeps only what is safe in the shell command). The panel is drawn in Liquid Glass (`NSGlassEffectView`, macOS 26) or the HUD material, which only the window server composites: to see its layout without the screen, render it off screen with `cacheDisplayInRect:toBitmapImageRep:` from a copy of the file with the glass swapped for a flat colour; its first text goes as `/brobro random ` TYPED (the skill's mode for quick questions), then the text as a bracketed paste: Claude Code folds a long paste into `[Pasted text #N]` and then runs no command at its start (checked on 2.1.304). Sent while Chrome is frontmost with Dispatch installed (`hotkey.dispatchable`), there is no window move: the terminal stays hidden and, once the text has gone (Claude is up and named by then, and Dispatch looks agents up by name), `hotkey.handToDispatch` runs `host.sh --open <persist_index>` on a thread, and on its exit 2 Control+Shift+D posted to Chrome's pid alone (`CGEventPostToPid`, Dispatch's `_execute_action` shortcut; Chrome opens a side panel only for a user's key or click). The name is the terminal's `SessionState.title` (Claude puts the name in the terminal title, which is where Cadre reads agent names; it survives a Cadre restart). Esc closes that terminal directly, not through `despawnSessionAtIndex` (nothing for Cmd+Shift+T, no reflow), and must clear `hidden` itself: `SessionState.despawn` leaves it set, and the next terminal in that slot would be born hidden. Keys typed in the panel must never reach a terminal: SDL still turns them into key events (window id 0 while the panel has the keyboard, dropped by `App.dispatchEvent`), `quick_panel.swallowsKey` drops them all while the panel is up, and it drops the key-up of the Esc that closed it, which SDL can report against the Cadre window that got the keyboard back (the runtime sends a bare Esc key-up to the shell). An NSPanel hides when its app is not active unless `setHidesOnDeactivate:NO`, and a borderless one can't have the keyboard unless `canBecomeKeyWindow` is overridden. The text is pasted once `prompt_box.onScreen` has held for `quick_entry_settle_ms`. It is `onScreen`, not `find`, on purpose: Claude Code 2.1.304 pins its input box to the bottom of the pane in its full-screen layout, but when it starts in the classic layout instead (always in a bare pty; seen once in seven starts in a tmux pane, cause unknown) the box sits right under the banner, at the top of a tall screen and above the 30 rows `find` looks at. The composer does not find the box there either, and docks after its 3 s fallback. To test without the keyboard, drive `App.openQuickEntry` and the panel's delegate functions from a throwaway patch in a hidden instance, with the panel's `orderFrontRegardless`/`makeKeyWindow` and `hotkey.bringForward` skipped (they take the screen and the keyboard), or post `flagsChanged` NSEvents to the app's own queue (`postEvent:atStart:`, which runs the local monitor). For the routing alone no real Claude is needed: point the patch's command at a script that prints Claude's title (`ESC ] 0 ; ✳ <name> BEL`) and an input box (a rule, `❯ `, a rule) and then execs a binary named `claude` that echoes its input (`agentInForeground` goes by the process name), and read the panes with `tmux capture-pane`. The panel's own controls can be run off screen in a small executable built from a copy of `macos_quick_panel.zig` with the two ordering calls taken out. Never synthesize system-wide Option taps: Claude Desktop answers the same double tap.

### Name Bar Path

```
SessionState cwd check -> git_dir.placeOf: the repo's key (hash of its common
    |                      .git dir, the same for subfolders and worktrees), its
    |                      name, and the worktree or branch ("" on main)
    v
Window render, each frame -> App.repo_colors.colorOf (render/repo_colors.zig):
    |                       a colour when another visible terminal in the window
    |                       is in the same repo -> SessionViewState.repo_color
    v
renderSessionOverlays draws, over the pane's text: the fade, the needs-you tint,
    the divider, the bar, its state box and its text (name_bar.Label, a texture
    per RenderCache entry, redrawn only when a name, colour or width changes)
```

`render/pane_frame.zig` divides a pane into its bar and its rows (`headOf`,
`contentOf`), in full view and in the grid. PTY sizing (`app/layout.zig`), the
renderer, mouse hits (`session_interaction.zig`) and the composer all go through
it. The bar is 18 pt plus pixels no whole row fits in, up to 22 pt, and at least
6 pt stay free under the last row.

The four colours are kept per repo for the process's lifetime (not persisted) and
shared by all windows; a colour moves to another repo only when all are taken and
its repo has not been drawn for 5 s. `git_dir.zig` also serves the worktree picker.

### External MCP Spawn / Close Path

```
MCP client
    | launches cadre-mcp over stdio
    v
src/mcp/main.zig
    | JSON-RPC initialize/tools/list/tools/call
    | validates spawn_session / close_session / reveal_session arguments; list_sessions takes none
    v
app/control.zig
    | scans per-instance discovery files in XDG_RUNTIME_DIR or stable per-user runtime dir
    | connects to cadre_control_<pid>.sock
    | spawn requests omit "op"; close requests carry "op":"close"; state requests "op":"state"
    v
Control socket listener thread in the running app
    | parses request and queues PendingSpawn or PendingClose, or for a state/snapshot
    | request waits (2 s at most) on the single QuerySlot
    | posts SDL wake event
    v
app/runtime.zig main loop
    | spawn: validates cwd, chooses or expands a grid slot, ensureSpawnedFresh();
    |        command typed into the new shell (pending_write), or with run_at_start
    |        set as its resume_cmd (CADRE_RESUME_CMD, run by the zsh wrapper)
    | close: resolves the session by id/slot, then despawnSessionAtIndex()
    |        (same close + relayout path as the close-pane keybinding)
    | state: App.stateJsonAlloc() snapshots windows + sessions into the QuerySlot
    | snapshot: the window renders that frame, Window.snapshotJsonAlloc() reads it
    |           back before SDL_RenderPresent and saves a PNG beside the socket
    v
Control response
    | spawn: status + session_id + slot_index, or stable error code
    | close: status + session_id, or stable error code (e.g. not_found)
    v
cadre-mcp MCP tool result
```

### Logging Path

```
std.log.scoped(...) callsite
    | compile-time scope + level
    v
main.zig std_options.logFn -> logging.zig
    | runtime min-level filter from [logging].min_level
    v
Structured log line (local timestamp with timezone offset, level, scope, msg, optional fields)
    | append to active file
    v
~/Library/Logs/Cadre/cadre.log (macOS)
    | if size > 10 MiB
    v
Rotate: rename active file to cadre-<UTC timestamp>.log and continue in new active file
```

### Entry Points

| Entry Point | Source | Description |
|------------|--------|-------------|
| SDL event queue | Keyboard, mouse, window events | Primary user interaction |
| PTY read | Shell process stdout/stderr | Terminal content updates |
| Unix domain socket | External AI tools | Status notifications (JSON) |
| Unix domain socket | `cadre-mcp`, `cadre state`, `cadre snapshot` | Local `spawn_session` / `close_session` / `reveal_session` / `list_sessions` / snapshot control requests |
| NSEvent modifier monitors | Keyboard, system-wide | The quick entry shortcut (double-tap Option), also while another app is in front |
| Config files | `~/.config/cadre/` | Startup configuration and persistence |

### Storage

| Store | Location | Contents |
|-------|----------|----------|
| Terminal cell buffer | In-memory (ghostty-vt) | Current screen + scrollback (up to 10KB default) |
| Glyph cache | GPU textures + in-memory LRU | Up to 4096 shaped glyph textures |
| Render cache | GPU textures per session | Cached terminal renders, epoch-invalidated |
| config.toml | `~/.config/cadre/config.toml` | User preferences (font, theme, UI flags, worktree location) |
| persistence.toml | `~/.config/cadre/persistence.toml` | Runtime state (window pos, font size, terminal cwds, agent session IDs) |
| cadre.log + archives | `~/Library/Logs/Cadre/` | Structured application logs with size-based rotation (10 MiB active-file threshold) |
| diff_comments.json | `<repo>/.cadre/diff_comments.json` | Per-repo inline diff review comments (unsent) |
| cadre_control_<uid>_<pid>.json | `XDG_RUNTIME_DIR`, or `~/Library/Caches/Cadre/runtime` on macOS / `~/.cache/cadre/runtime` elsewhere | Per-instance discovery file pointing `cadre-mcp` at a running app's local control socket |

### Exit Points

| Exit Point | Destination | Description |
|------------|-------------|-------------|
| PTY write | Shell process stdin | Encoded keyboard input |
| SDL renderer | Display | Rendered frames via GPU |
| Config write | Filesystem | Persisted window state and terminal cwds on quit |
| Log write | Filesystem | Structured log append and size-based rotation |
| URL open | OS browser | Cmd+Click hyperlinks via `os/open.zig` |

## Module Boundary Table

| Module | Responsibility | Public API (key functions/types) | Dependencies |
|--------|---------------|----------------------------------|--------------|
| `main.zig` | Thin entrypoint + global logging hook registration | `main()`, `std_options.logFn` | `app/runtime`, `logging` |
| `mcp/main.zig` | Separate `cadre-mcp` stdio MCP server. Handles JSON-RPC lifecycle methods and exposes the `spawn_session`, `close_session`, `reveal_session` and `list_sessions` tools. | `main()`, `run()` | `app/control` module import, std |
| `app/runtime.zig` | Application lifetime (`App`), per-window state and behavior (`Window`: create/destroy, handleEvent, pumpSessions, update, renderIfNeeded), frame loop, session spawning, config persistence, logging lifecycle/view-transition markers | `run()`, `App`, `Window` | `platform/sdl`, `session/state`, `render/renderer`, `ui/root`, `config`, `logging`, all `app/*` modules |
| `app/control.zig` | Local control channel shared by the app and `cadre-mcp`: spawn/close request schemas, discovery file, Unix socket listener, request queues, and response serialization. Close requests are discriminated on the wire by `"op":"close"`, state and snapshot requests by `"op":"state"` / `"op":"snapshot"` (answered through the one-slot `QuerySlot`). | `SpawnRequest`, `SpawnResponse`, `SpawnQueue`, `CloseRequest`, `CloseResponse`, `CloseQueue`, `Query`, `QuerySlot`, `startControlThread()`, `connectAndSendSpawnRequest()`, `connectAndSendCloseRequest()`, `connectAndRequestState()` | std (socket, thread, JSON) |
| `app/prompt_box.zig` | Finds Claude Code's own input box on a terminal's active screen from the first two cells of its bottom rows (a rule, rows starting with "❯", a rule), for the composer to sit on, and whether that input holds text of the user's (default-coloured, undimmed, or more than one row); `makeUiHost` runs it on every visible pane where Claude is live. `onScreen()` answers only whether the box is anywhere on the screen (quick entry's "Claude is up") | `find()`, `onScreen()`, `locate()`, `classify()`, `RowKind` | `ghostty-vt`, `ui/types` |
| `app/prompt_history.zig` | Reads Claude Code's prompt history (`~/.claude/history.jsonl`, its last 8 MiB) for the composer's up arrow: one conversation's prompts newest first (by `sessionId`, the id Claude's SessionStart hook reported for the pane), then the others sent in the pane's folder (`project`), with folded pastes restored from `pastedContents` or `~/.claude/paste-cache/<hash>.txt` and image tokens dropped. Undocumented format: unparsable lines are skipped | `load()`, `collect()`, `free()` | std |
| `app/terminal_history.zig` | Extract focused terminal scrollback + viewport text, strip ANSI escape sequences, convert OSC 133 prompt markers into reader-friendly prompt marker lines, and extract agent session IDs from PTY output for resumption | `extractSessionText()`, `extractTerminalText()`, `stripAnsiAlloc()`, `extractAgentSessionId()`, `buildResumeCommand()` | `session/state`, `ghostty-vt`, std |
| `app/*` (app_state, layout, ui_host, grid_nav, grid_layout, input_keys, input_text, terminal_actions, worktree) | Application logic decomposed by concern: state enums, grid sizing, UI snapshot building, navigation, input encoding, clipboard, worktree commands (with configurable external directory and post-create init) | `ViewMode`, `AnimationState`, `SessionStatus`, `buildUiHost()`, `applyTerminalResize()`, `encodeKey()`, `paste()`, `clear()`, `resolveWorktreeDir()` | `geom`, `anim/easing`, `ui/types`, `ui/session_view_state`, `colors`, `input/mapper`, `session/state`, `c` |
| `platform/sdl.zig` | SDL3 process init (`PlatformCore`: hints, SDL/TTF init, wake event) and per-window SDL window + Metal renderer + HiDPI sizes (`PlatformWindow`) | `initCore()`, `initWindow()`, `deinitWindow()`, `deinitCore()`, wake event helpers | `c` |
| `platform/objc.zig` | Objective-C runtime interop shared by the AppKit glue in `platform/`: class lookup, autoreleased strings, a typed `objc_msgSend`, autorelease pools for calls made from the frame loop | `send()`, `cls()`, `alloc()`, `string()`, `Pool`, `runtime` | objc runtime |
| `platform/macos_hotkey.zig` | The quick entry shortcut: global and local NSEvent `flagsChanged` monitors (their handler blocks built by hand as static global blocks) feeding `DoubleTap`, which fires on two quick presses of Option alone; and bringing Cadre in front of whatever app the user is in. arm64 macOS only; elsewhere every call is a no-op | `install()`, `take()`, `DoubleTap`, `bringForward()`, `Wake` | `platform/objc`, `c`, AppKit, CoreGraphics |
| `platform/macos_app_nap.zig` | Keeps Cadre out of App Nap: one `NSProcessInfo` activity (`NSActivityUserInitiatedAllowingIdleSystemSleep`) held for the app's life, begun at startup. A napped Cadre (all windows covered for a minute or so) ran every thread at background priority and answered control-socket spawns and reveals only once its window was shown again | `disable()` | `platform/objc`, Foundation |
| `platform/macos_quick_panel.zig` | Quick entry's box: one floating, non-activating NSPanel (a subclass built at runtime so that a borderless panel may have the keyboard, and so that Cmd keys mean an edit or nothing), placed by `panelFrame` near the bottom of the pointer's screen and growing upward with its text; drawn in the system's material (`makeCard`: an `NSGlassEffectView` from macOS 26, found by class name at run time, else an `NSVisualEffectView` with the HUD material) in the theme's light or dark, with system label colours and the theme's caret; in it an NSTextView (its placeholder, an undocumented AppKit property, names the agent picked) and, under it, a row with a borderless agent button that pops up an `NSMenu` filled from `Choices` ("New agent", then the running agents under their folders' names; `setPicked` keeps the checkmark, the button title and the placeholder in step), a borderless name field shown while "New agent" is picked, and a key hint. The text view's delegate maps editing commands with `command` (Return sends, a modified Return breaks the line, Tab opens the menu, Esc cancels; `nameCommand` for the name field) and reports through a pending event the frame loop polls, carrying the text and the `Target` picked. `agentLessThan` is the list's order and `agentName` what a written name is cut down to. `swallowsKey` tells the runtime which SDL keyboard events are the panel's. arm64 macOS only; elsewhere `show` returns false | `install()`, `show()`, `hide()`, `isOpen()`, `focus()`, `take()`, `swallowsKey()`, `panelFrame()`, `command()`, `nameCommand()`, `keyEquivalent()`, `agentLessThan()`, `agentName()`, `Choices`, `Target` | `platform/objc`, `platform/macos_hotkey` (`Wake`), AppKit |
| `platform/macos_titlebar.zig` | Tint the native macOS title bar to the theme background and place the app name at its right via NSWindow (objc_msgSend) | `style()` | `c`, AppKit |
| `input/mapper.zig` | SDL keycodes to VT escape sequences, shortcut detection | `encodeKey()`, modifier helpers | `c` |
| `c.zig` | C FFI re-exports (SDL3, SDL3_ttf constants) | `SDLK_*`, `SDL_*`, `TTF_*` re-exports | SDL3 system libs (via `@cImport`) |
| `session/state.zig` | Terminal session lifecycle: PTY, ghostty-vt, process watcher, foreground agent detection, graceful agent teardown at quit | `SessionState`, `AgentKind`, `init()`, `despawn()`, `deinit()`, `ensureSpawnedWithDir()`, `render_epoch`, `pending_write`, `detectForegroundAgent()`, `sendTermToForegroundPgrp()`, `drainOutputForMs()` | `shell`, `pty`, `vt_stream`, `cwd`, `font`, xev |
| `session/notify.zig` | Background notification socket thread and queue; handles status and story notifications | `NotificationQueue`, `Notification` (union: status/story), `startThread()`, `push()`, `drain()` | std (socket, thread) |
| `session/hosting.zig` | Detect hidden sessions serving a local TCP port ("hosting" badge in the hidden switcher): one `lsof` + one `ps` per poll, walking listener parent chains to each session's root pid (tmux pane pid when tmux-backed). macOS only; polled by `app/runtime.zig` only while the switcher modal is open | `detectHosting()` | `session/state`, `tmux`, std (subprocess) |
| `session/*` (shell, pty, vt_stream, cwd) | Shell spawning, PTY abstraction, VT parsing, working directory detection | `spawn()`, `Pty`, `VtStream.processBytes()`, `getCwd()` | std (posix), ghostty-vt |
| `os/host.zig` | `cadre host <program>`: Cadre-signed TCC process host for pane shells and agents (disclaimed re-exec, child supervision, signal forwarding, a hard link that keeps the program's file on disk while it runs) and the versioned bundle copy hosts run from (`prepareHostExe`). See ADR-016 | `isHostInvocation()`, `run()`, `prepareHostExe()`, `shouldForward()`, `keepFile()`, `pruneKept()` | std, libSystem (`posix_spawn`, libquarantine) |
| `voice_switch.zig` | The switches for voice readout of Claude's replies (the daemon in `~/.claude/tts/`, outside Cadre): terminal N (N = `CADRE_SESSION_ID` = `persist_index`, which Claude Code's hooks inherit) talks while `unmuted/<N>` exists, else is quiet while `~/.claude/tts/off` or `muted/<N>` exists, else talks (`voiceOf`). The mic turns one terminal on (removes `muted/<N>`, and creates `unmuted/<N>` while `off` exists) or off (removes `unmuted/<N>`, creates `muted/<N>`); the pill turns every terminal on (removes `off` and every `muted/*`) or off (creates `off`, removes every `unmuted/*`). Turning off sends `POST /stop` (or `/stop?session=N`) to `127.0.0.1:47321` from a detached thread (a refused connection means nothing is playing). `SessionState.despawn` removes both of N's files (`forget`), since a later terminal can get N. `App.pollVoice` reads them once a second into `SessionState.voice` and `UiHost.voice_on`, which is on while any terminal talks | `Voice`, `voiceOf()`, `isOn()`, `set()`, `voiceOfTerminal()`, `setTerminal()`, `forget()` | std (fs, net, Thread) |
| `tmux.zig` | tmux-backed session persistence (on by default when `tmux` is present): resolves tmux, manages a stable private socket + transparent-layer config, and builds the per-session `new-session -A` wrapper so shells/agents survive an Cadre restart and reattach live (see ADR-015) | `Persist`, `buildPersist()`, `freePersist()` | std (posix) |
| `render/pane_frame.zig` | How a pane is divided into name bar and rows | `headOf()`, `contentOf()`, `Head.mix()` | `geom`, `dpi` |
| `render/name_bar.zig` | A name bar's text: repo, branch or worktree, agent, shortened to fit; in the terminal's font | `Names`, `Fonts`, `Label` | `c`, `git_dir` |
| `render/renderer.zig` | Scene rendering: terminals, name bars, animations, terminal scrollbar painting; in full view and on a settled grid tile, `liftPromptRows` redraws the top rule and prompt mark of Claude's input box higher when the composer's box has grown above it (`ui/types.PromptLift`) | `render()`, `RenderCache`, per-session texture management | `font`, `font_cache`, `gfx/*`, `anim/easing`, `app/app_state`, `ui/components/scrollbar`, `c` |
| `font.zig` + `font_cache.zig` | Font rendering, HarfBuzz shaping, glyph LRU cache, shared font cache | `Font`, `openFont()`, `renderGlyph()`, `FontCache`, `getOrCreate()` | `font_paths`, `c` (SDL3_ttf) |
| `gfx/*` (box_drawing, primitives, icons) | Procedural box-drawing characters (U+2500-U+257F), rounded/thick border helpers, bezier arrow rendering, and small icons drawn from shapes (the composer's pencil, `>_` prompt and microphone; the strip's ☰ menu) | `renderBoxDrawing()`, `drawThickLine()`, `drawRoundedRect()`, `drawThickBorder()`, `fillRoundedRect()`, `renderBezierArrow()`, `icons.pencil()`, `icons.prompt()`, `icons.mic()`, `icons.menu()` | `c` |
| `ui/root.zig` | UI component registry, z-index dispatch, action drain | `UiRoot`, `register()`, `handleEvent()`, `update()`, `render()`, `needsFrame()` | `ui/component`, `ui/types` |
| `ui/component.zig` | UI component vtable interface | `UiComponent`, `VTable` (handleEvent, update, render, hitTest, wantsFrame, deinit) | `ui/types`, `c` |
| `ui/types.zig` | Shared UI type definitions | `UiHost`, `UiAction`, `UiActionQueue`, `UiAssets`, `SessionUiInfo` | `app/app_state`, `colors`, `font`, `geom` |
| `ui/session_view_state.zig` | Per-session UI interaction state (selection, scroll, hover, agent status, scrollbar fade/drag state) | `SessionViewState` (selection, scroll offset, hover, status, terminal scrollbar state) | `app/app_state` (for `SessionStatus` enum), `ui/components/scrollbar` |
| `ui/components/grid_divider.zig` | The lines between grid tiles: hover shows a resize cursor and an accent bar, a drag emits `UiAction.MoveGridLine` (with `done` on the release, or when the button is found up), a double-click `UiAction.ResetGridLines`. `lineAt` picks the inner line whose thin band holds a point (the nearer one where two cross) | `GridDividerComponent`, `lineAt()` | `ui/types`, `ui/first_frame_guard`, `dpi`, `c` |
| `ui/components/context_menu.zig` | Right-click context menu: Paste plus the window/terminal shortcuts; Move to Main Window (listed outside the main window, which the app marks each frame as the one with the most visible terminals) queues `MoveSessionToWindow`; other items except Paste are executed by pushing the equivalent Cmd key event (tagged with the window id) back into SDL so the existing handlers run | `ContextMenuComponent`, `Layout`, `clampOrigin()`, `keyEventFor()` | `ui/types`, `gfx/primitives`, `font_cache`, `dpi`, `geom`, `c` |
| `ui/components/composer.zig` | Composer: a native text box for the focused pane while Claude runs there (`SessionUiInfo.claude_live`). In full view and on the focused grid tile it sits on Claude's own input box (`SessionUiInfo.prompt_box`, held through `spot_grace_ms` so a redraw in progress doesn't drop it): `surfaceOf` gives the pane's rows as the renderer lays them out (the window, or the tile in the grid font), `inlineRect`/`inlineRows` cover that box's text rows right of the prompt mark and grow upward with the draft, `promptLift` tells the renderer how far (read by the runtime through `promptLiftNow`), and the PTY gives up nothing. A toggle drawn on the rule under the input box (`toggleRect`; a `gfx/icons` pencil while on, a `>_` prompt while off) turns the composer off and on (`user_hidden`), with the terminal's own voice switch left of it (`micRect`, shown while `UiHost.voice_on` is non-null, emitting `UiAction.ToggleTerminalVoice`; from `SessionUiInfo.voice`: red while muted on its own, grey and crossed out while quiet because voice is off everywhere), sliding the box off the bottom of its pane (the window, or its tile, where it is cut off) and back over `slide_ms` (`slideFraction`, `slidRect`, tinted by `slideBackground`; the lift is in pixels so the rule and mark follow the slide); off lasts only for the input box it was set on (`trackSpot` turns it back on for another pane's box, or the same pane's after a dialog or a change of view), and the composer also steps aside by itself (`off`, `setOff`) while Claude's own input holds text the box would hide (`PromptBox.typed`), until the toggle forces it on or that input empties, and while Claude's keyboard is on the agent list under its input (`PromptBox.away`: a row under the box starts with Claude's selection mark; the toggle can't override this one, as a send would drive that list) (image tokens alone, `[Image #1]`, are not such text: `PromptBox.lead` counts their cells, `inlineRect` starts the box right of them, `promptLift` carries them up with the mark, and Backspace in an empty box goes to Claude to take the last one off; and for `paste_settle_ms` after ⌘V sends an image, `steady` keeps the box at its rows while Claude folds its status lines into one "Pasting…" row and its input box drops and comes back, with `PromptBox.drop`/`PromptLift.drop` telling `renderer.liftPromptRows` to draw the rows under the input that much higher); there a click on the terminal leaves the keyboard in the box. Unfocused tiles' drafts are drawn on their own prompt rows (`drawInlinePreviews`). With no input box on screen the composer hides, except that a run which has never found one docks the box after `fallback_delay_ms` (`fallbackDock`). Only as that fallback is the box docked: at the bottom of the window (the PTY gives up those rows) or of the focused tile (`dockArea`). Docked, every Claude tile has a box row (`tileBoxPx`: the live box's height on the focused tile, one line elsewhere, so moving focus between tiles never resizes a terminal). Its PTY gives up the row plus a small gap above it (`gridReservePx` → `layout.reservedGridSize`, which spends the spare pixels under the last row before whole rows; refreshed by `Window.refreshGridReserves` only when a reserve changes). The row sits that gap under the terminal's last row (`placeBox`/`tileBoxRect`, measured from `SessionUiInfo.term_h_px`). Routes keys between the box and the terminal (`routeKeyDown`), with plain Up from the empty box first recalling Claude's prompt history into the box and Up/Down walking it like a shell's (`historyKey`, `app/prompt_history`, keyed by `SessionUiInfo.claude_session`; a resize scrolls the text view back to its top or its caret, `AppKitView.revealCaret`), arbitrates keyboard focus between the AppKit text view and SDL text input (yielding to Claude's approval prompts via `SessionUiInfo.approval_pending`, which focusing the pane doesn't clear, and to overlays that type into their own field via `UiHost.text_entry_open`), hides whenever a higher UI component covers it (`UiRoot.hitTestAbove`), keeps per-terminal drafts by `persist_index` (persisted on the terminal's tmux session as a base64 user option via `UiAction.SaveComposerDraft` → `tmux.setComposerDraft`, one second after the last edit and on every hide/switch/send, and seeded back at window creation by `Window.restoreComposerDraft`), and emits `ComposerSubmit` (bracketed paste + Return) and `SetComposerHeight` (the focused PTY is sized to the rows above it) | `ComposerComponent`, `routeKeyDown()`, `shouldShow()`, `composerRect()`, `surfaceOf()`, `inlineRect()`, `inlineRows()`, `promptLift()`, `toggleRect()`, `micRect()`, `normalizeSubmitText()` | `ui/components/composer_view`, `app/prompt_history`, `gfx/icons`, `ui/root`, `ui/types`, `ui/first_frame_guard`, `dpi`, `geom`, `c` |
| `ui/components/composer_view.zig` | The composer's AppKit side: an NSTextView in an NSScrollView added over the SDL view through the objc runtime (typed `objc_msgSend` shim, delegate class built at runtime) — plain text, no smart substitutions, spellcheck on. The delegate vetoes editing commands for keys routed to the terminal (`commandAction`) and stops SDL text input the instant the box is clicked (AppKit delivers that click to the text view, never to SDL). `setStyle` switches between the docked look (system font, padded) and the terminal look (the terminal's font by the font file's name, no padding, and, as the layout manager's delegate, every line exactly one cell tall with the terminal's baseline). arm64 macOS only; elsewhere `create` returns null | `ComposerView`, `commandAction()`, `Edit`, `Style` | `geom`, `c`, AppKit (objc runtime) |
| `ui/first_frame_guard.zig` | Idle throttle bypass for visible state transitions | `FirstFrameGuard`, `markTransition()`, `markDrawn()`, `wantsFrame()` | (none) |
| `ui/components/markdown_parser.zig` | Shared markdown parser for reader mode and story overlays. Parses headings, paragraphs, lists (including task checkboxes), blockquotes, markdown tables, fenced code, horizontal rules, inline styles (bold/italic/code/strikethrough/link), and prompt separator blocks. In story mode (`parseStory()`), additionally handles `story-diff` fenced blocks, code block metadata JSON, anchor extraction (`**[N]**` in prose, `<!--ref:N-->` in code), and per-line paragraph emission. | `parse()`, `parseStory()`, `freeBlocks()`, `DisplayBlock`, `StyledSpan`, `CodeBlockMeta`, `CodeLineKind`, `ParseOptions` | std |
| `ui/components/markdown_renderer.zig` | Line layout engine that wraps parsed markdown blocks into renderable lines and style runs, including prompt-separator and story-specific line kinds (diff headers, diff lines, code lines with anchor/kind metadata) | `buildLines()`, `freeLines()`, `RenderLine`, `RenderRun` | `ui/components/markdown_parser` |
| `ui/components/search_utils.zig` | Shared search utilities for overlays: case-insensitive substring find, match rebuilding, search bar rendering, and text texture creation | `SearchMatch`, `TextTex`, `findCaseInsensitive()`, `rebuildMatches()`, `renderSearchBar()`, `makeTextTexture()` | `gfx/primitives`, `font_cache`, `dpi`, `geom`, `c` |
| `ui/components/reader_overlay.zig` | Fullscreen reader overlay for the selected terminal history (full view or grid selection) with live markdown updates, centered reading-width layout, bottom pinning, jump-to-bottom, incremental search, clickable links, shared scrollbar interactions, styled inline markdown in table cells, and left-to-right gradient prompt separators | `ReaderOverlayComponent`, `toggle()` | `ui/components/fullscreen_overlay`, `ui/components/scrollbar`, `ui/components/search_utils`, `app/terminal_history`, `ui/components/markdown_parser`, `ui/components/markdown_renderer`, `os/open`, `font_cache`, `geom`, `c` |
| `ui/components/*` | Individual overlay and widget implementations conforming to `UiComponent` vtable. Includes: help overlay, worktree picker, recent folders picker (with instant search filtering), diff viewer (with inline review comments), story viewer (PR story file visualization with rich markdown, anchor badges, bezier arrows, clickable links, and Cmd+F search — uses shared markdown parser/renderer pipeline and shared search utilities), reader mode overlay (uses shared search utilities), find-in-terminal bar (⌘F: searches the focused pane's scrollback/screen, highlights the current match via the terminal's own selection + viewport scroll, reuses shared search-bar rendering), fullscreen overlay helper (shared animation/scroll/close logic embedded by story, diff, and reader overlays), reusable aqua-style scrollbar widget, session interaction, toast, quit confirm, quit-blocking overlay, restart buttons, escape hold indicator, metrics overlay, global shortcuts, pill group (also owns the corner tray: Cadre Dispatch's toolbar glyph (a dim-text rounded frame around 2x2 panes, the live one orange), set in from the corner with the gap still part of its hit area, that drives `expanding_overlay.reveal` so the strip (the voice pill, and the ⊞ even-lines pill (`UiAction.ResetGridLines`, while the grid has more than one tile) and the ☰ menu pill it draws itself) slides in on hover / when an overlay opens and slides away otherwise; hovering the menu pill drives `expanding_overlay.menu_reveal`, sliding the `in_menu` pills (help, recent folders, worktree, hidden count) out from under it), voice pill (global voice readout switch, `UiAction.ToggleVoice`), expanding overlay helper, button, confirm dialog, marquee label, hotkey indicator, flowing line, hold gesture detector. | Each component implements the `VTable` interface; overlays toggle via keyboard shortcuts or external commands and emit `UiAction` values. | `ui/component`, `ui/types`, `anim/easing`, `font`, `metrics`, `url_matcher`, `ui/session_view_state` |
| `logging.zig` | File-backed structured logger with runtime level filtering and size-based rotation | `init()`, `deinit()`, `logFn()`, `writeEvent()`, `writeStartupMarker()`, `writeShutdownMarker()` | std |
| Shared Utilities (`geom`, `colors`, `dpi`, `config`, `logging`, `metrics`, `url_matcher`, `os/open`, `anim/easing`) | Geometry primitives, theme/palette management plus the chrome surface helpers (`Theme.surface(level)`, `chromeBorder()`, `chromeText()`, `chromeTextDim()`, `hoverOverlay()`, `scrim()`) that every UI panel derives its colors from, DPI scaling helpers, TOML config loading/persistence, file-backed logging, performance metrics, URL detection, cross-platform URL opening, easing functions | `Rect`, `Theme`, `Config`, `logFn`, `Metrics`, `dpi.scale()`, `matchUrl()`, `open()`, `easeInOutCubic()`, `easeOutCubic()` | std, zig-toml, `c` |

## Key Architectural Decisions

### ADR-001: Five-Layer Single-Thread Architecture

- **Decision:** Organize the application into five layers (entrypoint, platform, session, rendering, UI overlay) running on a single main thread with bounded background threads only for blocking external I/O and quit-time agent teardown.
- **Context:** A terminal multiplexer needs tight control over frame timing, event ordering, and GPU resource management. Multi-threaded rendering introduces synchronization complexity without clear benefit for a UI-bound application. Notification and control sockets are isolated on listener threads because their accept/read paths must not block the frame loop.
- **Alternatives considered:**
  - *Multi-threaded rendering* -- rejected because SDL3 renderers are not thread-safe, and the complexity of synchronizing terminal state across threads outweighs the marginal throughput gain.
  - *Async I/O everywhere* -- rejected because the frame loop is inherently synchronous (poll, update, render, present), and async patterns add indirection without improving latency for a 60 FPS UI.
- **Date:** 2025 (initial architecture)

### ADR-002: Component-Based UI Overlay System with VTable Dispatch

- **Decision:** UI overlays are implemented as components registered with a central `UiRoot` registry, each conforming to a `VTable` interface (handleEvent, update, render, hitTest, wantsFrame, deinit). Components are dispatched by z-index, highest first.
- **Context:** The application has 16+ distinct UI elements (help overlay, worktree picker, diff viewer, reader mode, toast, quit dialog, etc.) that need independent lifecycle management, event handling priority, and rendering order. A centralized registry prevents ad-hoc event handling scattered across the main loop.
- **Alternatives considered:**
  - *Immediate-mode GUI* -- rejected because retain-mode components with cached textures reduce per-frame CPU work, and the vtable pattern is idiomatic in Zig for polymorphic dispatch.
  - *Ad-hoc event handling in main.zig* -- rejected because it leads to unmaintainable event switch growth as UI features are added; the component pattern isolates concerns.
- **Date:** 2025 (initial architecture)

### ADR-003: UiAction Queue for UI-to-App Mutations

- **Decision:** UI components never mutate application state directly. Instead, they push `UiAction` values (a tagged union) to a queue that the main loop drains after all component updates complete.
- **Context:** Direct mutation from UI components would create ordering dependencies between components and the main loop. A queue decouples intent from execution, making it safe to add/remove/reorder components without breaking state transitions.
- **Alternatives considered:**
  - *Direct callback functions* -- rejected because callbacks create implicit coupling and make it hard to reason about mutation ordering.
  - *Event bus / pub-sub* -- rejected as over-engineered for a single-process application; a simple queue with a typed union is sufficient and type-safe.
- **Date:** 2025 (initial architecture)

### ADR-004: Epoch-Based Render Cache Invalidation

- **Decision:** Each `SessionState` maintains a monotonic `render_epoch` counter that increments on terminal content changes. The renderer's `RenderCache` tracks the last presented epoch per session and only re-renders when epochs diverge.
- **Context:** Re-rendering all terminal cells every frame is expensive (glyph shaping, texture creation). Most frames in a multi-terminal grid have no changes in most sessions. Epoch comparison is O(1) per session and avoids deep content diffing.
- **Alternatives considered:**
  - *Dirty-flag per cell* -- rejected because tracking individual cell changes is memory-intensive and the granularity is unnecessary when the renderer caches entire session textures.
  - *Timer-based refresh* -- rejected because it wastes GPU cycles re-rendering unchanged terminals and introduces visible latency for changed ones.
- **Date:** 2025 (initial architecture)

### ADR-005: ghostty-vt for Terminal Emulation

- **Decision:** Use ghostty-vt (from the Ghostty terminal project) as the VT state machine and ANSI parser rather than implementing one from scratch.
- **Context:** Terminal emulation is a complex domain with thousands of edge cases (escape sequences, Unicode handling, alternate screen buffers, scrollback, etc.). ghostty-vt is a mature, well-tested implementation written in Zig, making it a natural fit for a Zig application.
- **Alternatives considered:**
  - *Custom VT parser* -- rejected because building a correct VT100/xterm-compatible parser is a multi-year effort and a maintenance burden orthogonal to the product goal.
  - *libvterm (C library)* -- rejected because it requires C FFI overhead and memory management coordination; ghostty-vt integrates natively with Zig's type system and allocator model.
- **Date:** 2025 (initial dependency choice)

### ADR-006: SDL3 for Rendering and Input

- **Decision:** Use SDL3 as the platform abstraction layer for window management, GPU-accelerated 2D rendering, input events, and font rendering (via SDL3_ttf with HarfBuzz).
- **Context:** The application needs cross-platform window management, hardware-accelerated texture rendering, and HiDPI support. SDL3 provides all of these with a C API that Zig can import directly via `@cImport`.
- **Alternatives considered:**
  - *Native platform APIs (AppKit/Metal)* -- rejected because it locks the project to macOS; SDL3 allows future Linux/Windows porting.
  - *Vulkan/OpenGL directly* -- rejected because 2D terminal rendering does not need low-level GPU control, and SDL3's renderer API is sufficient and simpler.
  - *Electron / web-based* -- rejected for performance and resource usage; a native Zig application has sub-millisecond event latency and minimal memory overhead.
- **Date:** 2025 (initial dependency choice)

### ADR-007: Lazy Session Spawning

- **Decision:** Only session 0 spawns a shell process on startup. Additional sessions spawn on first user interaction (click or keyboard navigation).
- **Context:** Users may configure a grid with many slots but only actively use a few. Eagerly spawning all shells wastes system resources (PTY file descriptors, process table entries, memory for terminal buffers) and slows startup.
- **Alternatives considered:**
  - *Eager spawn all* -- rejected because startup time scales linearly with session count, and unused PTYs waste kernel resources.
  - *Spawn on first output* -- rejected because sessions need a shell to produce output; spawn-on-interaction is the natural trigger.
- **Date:** 2025 (initial design)

### ADR-008: Procedural Box-Drawing Characters

- **Decision:** Box-drawing characters (U+2500-U+257F) are rendered procedurally via line/rectangle primitives rather than using font glyphs.
- **Context:** Font-based box-drawing characters often have alignment issues: gaps between cells, inconsistent line widths, or mismatched metrics across font families. Procedural rendering guarantees pixel-perfect alignment regardless of the chosen font.
- **Alternatives considered:**
  - *Font glyph rendering* -- rejected because alignment varies by font and size; even monospace fonts often have subpixel gaps in box-drawing characters.
  - *Pre-rendered sprite atlas* -- rejected because it doesn't scale with DPI or font size changes.
- **Date:** 2025 (rendering implementation)

### ADR-009: Thread-Safe Notification Queue for External Tool Integration

- **Decision:** External AI tools communicate with Cadre via a Unix domain socket. A dedicated background thread accepts connections, parses single-line JSON messages, and pushes to a thread-safe queue. The main loop drains this queue once per frame.
- **Context:** AI coding agents (Claude Code, Codex, Gemini) need to signal state changes (start, awaiting_approval, done) to trigger visual indicators. Socket I/O must not block the render thread, but state updates must be applied synchronously during the frame loop to avoid race conditions with rendering.
- **Alternatives considered:**
  - *Polling a file or pipe* -- rejected because it introduces latency and filesystem overhead; sockets provide immediate delivery.
  - *D-Bus or platform IPC* -- rejected because it adds platform-specific dependencies; Unix domain sockets are simple and portable across macOS and Linux.
  - *Direct main-thread socket polling* -- rejected because accept/read can block; a background thread with a lock-free queue provides non-blocking integration.
- **Date:** 2025 (notification system implementation)

### ADR-010: TOML-Based Dual Configuration (User Prefs + Runtime State)

- **Decision:** Configuration is split into two TOML files: `config.toml` for user-editable preferences (font, theme, UI flags) and `persistence.toml` for auto-managed runtime state (window position, font size, terminal cwds, recent folders).
- **Context:** Mixing user preferences with volatile runtime state in a single file leads to merge conflicts and confusion when users manually edit configuration. Separating them allows `config.toml` to be version-controlled or shared, while `persistence.toml` is machine-specific and auto-managed.
- **Alternatives considered:**
  - *Single config file* -- rejected because auto-saving window position into a user-edited file causes unexpected diffs.
  - *JSON or YAML* -- rejected because TOML is designed for configuration files, has clear section semantics, and the zig-toml library provides native Zig integration without C FFI.
  - *SQLite for persistence* -- rejected as over-engineered for a handful of key-value pairs; TOML is human-readable and easy to debug.
- **Date:** 2025 (configuration system implementation)

### ADR-011: Hardcoded Keybindings

- **Decision:** All keyboard shortcuts are hardcoded in the source code. There is no user-configurable keybinding system.
- **Context:** The application has a small, focused set of shortcuts (Cmd+N, Cmd+W, Cmd+T, Cmd+Shift+N, Cmd+D, Cmd+R, Cmd+/, Cmd+1-0, Cmd+Return, Cmd+Q, plus overlay-local bindings like Cmd+F in reader mode). A configurable keybinding system adds significant complexity (parser, conflict detection, documentation generation) for marginal user benefit at this stage.
- **Alternatives considered:**
  - *Config-driven keybindings* -- deferred, not rejected; may be added as the shortcut set grows, but current simplicity is preferred during early development.
- **Date:** 2025 (input system implementation)

### ADR-012: FirstFrameGuard Pattern for Idle Throttle Bypass

- **Decision:** When a UI component transitions to a visible state (modal opens, gesture starts), it uses a `FirstFrameGuard` to signal the frame loop that an immediate render is needed, bypassing idle throttling.
- **Context:** The frame loop throttles to ~20 FPS when idle (no terminal output or user input). Without the guard, newly visible UI elements would appear with up to 250ms delay, creating a perceived lag. The guard ensures the first frame of a transition renders immediately.
- **Alternatives considered:**
  - *Always render at full rate* -- rejected because it wastes CPU/GPU when nothing is changing, impacting battery life on laptops.
  - *SDL event injection* -- rejected because synthetic events pollute the event queue and complicate event handling logic.
- **Date:** 2025 (UI system refinement)

### ADR-013: Synchronous I/O in UI Overlays for Git and Small-File Persistence

- **Decision:** UI overlay components may perform synchronous I/O on the main thread for two categories of operations: (1) running short-lived `git` commands (e.g., `git diff`, `git rev-parse`) whose output is needed immediately for rendering, and (2) reading/writing small per-repo data files (e.g., `<repo>/.cadre/diff_comments.json`).
- **Context:** The diff overlay needs `git diff` output to render its content and persists inline review comments as a small JSON file. ADR-009 establishes that blocking I/O should go on a background thread, but these operations complete in single-digit milliseconds for typical repositories and small data files. Introducing a background thread with a callback-based rendering pipeline for each git command would add significant complexity (deferred rendering, loading states, race conditions with overlay visibility) for negligible latency improvement.
- **Constraints:** This exception applies only when the data is small and the command is fast. Large or potentially slow operations (e.g., network I/O, cloning, `git log` on deep histories) must still use the background thread pattern from ADR-009.
- **Alternatives considered:**
  - *Background thread + queue for all git commands* -- deferred; would require deferred rendering with loading states in the overlay, adding complexity disproportionate to the latency risk. May be revisited if git operations become noticeably slow on large repositories.
  - *Lazy/cached persistence* -- partially adopted; comments are only saved on overlay close and on comment submit, not on every keystroke.
- **Date:** 2025 (diff overlay inline comments)

### ADR-014: Agent Session Detection, Persistence, and Resumption

- **Decision:** Cadre detects running AI agents at quit time, captures their session UUIDs, persists them in `persistence.toml`, and automatically resumes them on next launch. The quit-time teardown runs asynchronously on a background worker thread while the main thread keeps rendering terminal updates.
- **Context:** To persist an agent's session ID for resumption on next launch, Cadre must capture the session UUID that the agent prints to the PTY during graceful shutdown. The quit sequence is: detect running agent via macOS `sysctl`/process inspection → start a background teardown worker → worker launches one teardown task per detected agent session in parallel; each task injects `Ctrl+C` twice (all supported agents), waits, retries once, and finally sends SIGTERM as last resort → main thread continues polling PTY output/rendering terminals (including post-exit PTY drain only for sessions with active quit capture while they are still allocated), so users can see agents stopping in real time and trailing output is not dropped → a full-screen `quit_blocking_overlay` blocks all input and renders a shimmering gray veil while teardown is in progress → after worker completion, runtime performs a bounded drain-until-quiet pass over all affected PTYs to capture trailing output that arrived after the worker reported done → Cadre extracts UUIDs only from PTY bytes captured after shutdown begins (not full history) and persists successful captures to `persistence.toml`.
- **Agent detection strategy:** `session/state.detectForegroundAgent()` reads the foreground process-group leader's process image name (`kp_proc.p_comm`) via `sysctl KERN_PROC_PID`. If `p_comm` is `"claude"`, `"codex"`, or `"gemini"`, the agent is identified directly. If `p_comm` is `"node"`, `KERN_PROCARGS2` is read to inspect `argv[1]`; if the script path contains `"claude"`, `"codex"`, or `"gemini"`, the corresponding agent is matched. This uniform approach covers both direct binaries and Node.js-wrapped agents.
- **Resume-command injection:** On next launch, `app/runtime.zig` reads the persisted `agent_type` and `agent_session_id` from `persistence.toml`. If both are present, it appends the resume command (e.g., `claude --resume <uuid>`) to `session.pending_write` immediately after spawning the shell. The shell reads this input once it is ready, so no timing synchronization is needed.
- **Layer boundary:** `app/runtime.zig` owns quit orchestration (worker lifecycle, PTY exit signaling by fd, persistence timing) and UI blocking state. `session/state.zig` owns agent detection and session metadata access. `app/terminal_history.zig` owns text analysis (UUID extraction). UI components (`ui/components/quit_blocking_overlay.zig`) own the visual/input lock behavior.
- **Alternatives considered:**
  - *Synchronous main-thread teardown with blocking reads* -- rejected because it freezes UI rendering during agent shutdown and obscures progress from users.
  - *OSC/socket notification from agents* -- rejected because it requires agents to support a custom protocol; the PTY output approach works with unmodified agent binaries.
  - *Skip UUID persistence, always start fresh* -- rejected because it loses long-running agent context; resumption is a core user value.
- **Date:** 2026-02-23 (agent session persistence)

### ADR-015: tmux-Backed Persistent Agent Sessions (on by default)

- **Decision:** On by default whenever `tmux` is on `PATH` (originally gated behind an `CADRE_PERSIST_SESSIONS=1` opt-in, since removed — the feature is now inherent), spawn each shell *inside* a detached tmux session (`tmux -S <socket> -f <conf> new-session -A -s cadre-<epoch>-<n> ... -- <shell> -l`) instead of as a direct child of Cadre. On restart, `new-session -A` reattaches to the live session, so a running agent (claude/codex/gemini) keeps its full in-memory context instead of being killed at quit and resumed from a possibly-stale local transcript.
- **Context:** ADR-014 tears agents down at quit, scrapes their session UUID, and resumes via `claude --resume <uuid>` on next launch. When Claude Code's cloud bridge stalls local transcript writes, that resume reloads a rewound conversation — recent context appears lost. Making the agent process itself survive the restart sidesteps the resume path entirely for the common case (Cadre restart while the machine stays up).
- **Mechanism:**
  - tmux's server double-forks out of Cadre's process tree, so quitting Cadre (or the reload script) only drops the thin client; the server, shell, and agent live on detached.
  - `new-session -A` is create-or-attach: it creates the session on first launch and reattaches to the live one afterward. `-e` environment (session id, notify socket, resume command, `FORCE_HYPERLINK=1`) applies only on fresh creation, so the resume-command fallback runs after a reboot but stays inert on a live reattach. `FORCE_HYPERLINK=1` rides along both here and in the child env (`setDefaultEnv` in `shell.zig`) because hyperlink-capable CLIs (Claude Code, supports-hyperlinks users) don't recognize `TERM_PROGRAM=Cadre` and would otherwise strip OSC 8 links down to plain colored text; the `-e` copy covers new sessions on tmux servers whose global env predates the variable.
  - Resume-id capture (what makes the reboot fallback actually work): the `-e CADRE_RESUME_CMD` only helps if the agent's session id is already in `persistence.toml` before the reboot — a power cycle SIGKILLs the process with no chance to scrape the id at shutdown. The id is captured *live* while the agent runs, via Claude's `SessionStart` hook (`cadre agent-session` → notify socket → the `.agent_session` handler → a same-frame persistence flush). Cadre auto-installs that hook at startup, before the restore spawns, via `shell.ensureClaudeHookInstalled` (runs `cadre hook claude`, which is idempotent and starts from an empty settings file on a fresh machine), so resume-across-reboot works without the user first running `cadre hook claude` by hand.
  - A generated config (`cadre-tmux.conf`) makes tmux a transparent layer: no status bar, `prefix None` + `unbind-key -a` (so Ctrl-B etc. pass through to the agent), `escape-time 0`, 50k-line scrollback, truecolor passthrough, `destroy-unattached off`.
  - Quit needs no special-casing: at quit the PTY's foreground process is the tmux client, not the agent, so `detectForegroundAgent` returns null and the ADR-014 teardown naturally no-ops — the agent is never interrupted.
  - Identity is per session: the session is named `cadre-<epoch>-<persist_index>`. `persist_index` is a per-session identity assigned at creation and never rewritten by grid compaction; `epoch` is a random per-install token (`config.Persistence.persist_epoch`, minted on first launch and persisted). The socket is a single stable per-user path, so reattach finds the session across restarts. (Keying the name off the mutable grid `slot_index` used to let a new terminal attach to — and clone — a live session; see the slot-name limitation below.)
  - Graveyard drain: the socket is shared across every launch and tmux never auto-removes a detached session, so old sessions piled up unbounded — and a bare `cadre-<n>` from a new launch collided with a same-named fossil, making `new-session -A` reattach to the wrong (weeks-old) session. The `<epoch>` prefix makes each install's names disjoint from other installs' and from all pre-epoch fossils, so a new run never reattaches to a stranger's session. After reattaching to its own sessions at startup (which then hold a client and read as *attached*), `tmux.reapDetachedSessions` kills every *detached* session on the socket, draining the graveyard while sparing live panes (ours and any other running instance's).
  - Scrollback routing: the shell runs full-screen *inside* tmux, so scrolled-off lines live in tmux's history buffer, not Cadre's ghostty-vt scrollback. Wheel events are routed to tmux copy-mode out-of-band (`tmux.scrollHistory` → `copy-mode -e` + `send-keys -X -N <n> scroll-{up,down}`), so panes scroll in both grid and focus view without turning on tmux mouse mode (which would hijack clicks/drag-select).
- **Layer boundary:** `tmux.zig` (a session-layer helper alongside `shell.zig`/`pty.zig`) owns tmux specifics; `shell.zig` builds the wrapped argv in the forked child; `session/state.zig` decides per-spawn whether to wrap. Null (tmux not on `PATH`) spawns a direct shell exactly as before, so the feature degrades gracefully when tmux is absent.
- **Known limitations (accepted; phase-1 scope):**
  - *Attention state on reattach* — status notifications route by a per-spawn numeric id over a pid-based socket, both regenerated each launch, so a reattached agent's status (awaiting_approval, etc.) is not delivered/matched. Fixing it correctly requires a stable, persisted per-session identity.
  - *Scrollback under tmux* — live history lives in tmux's 50k-line buffer, not Cadre's. Wheel-scroll reaches it via tmux copy-mode (`tmux.scrollHistory`). copy-mode is modal, but the next keystroke cancels it (`tmux.cancelCopyMode`, called from `SessionState.sendInput` when `scrolled_in_copy_mode` is set) so typing snaps back to the live prompt; scrolling to the bottom also auto-exits (`-e`). On reattach, history above the visible screen is still not repainted Cadre-side. Conversation state is intact.
  - *Full reboot* — when the tmux server is gone there is no live session to reattach; the slot spawns a fresh shell and re-runs `claude --resume <id>` from the id captured live before the reboot (see *Resume-id capture* above). Parity with an app-restart is limited to the *resumable* state — same terminals, slots, and cwd, each agent resumed from its transcript — not the live in-memory context, which cannot survive a power cycle. Resume still degrades to a bare shell in the saved cwd when no id was captured: Codex/Gemini have no live-capture hook yet (their id is only scraped at graceful quit, which a reboot skips), and non-macOS restores no terminals at all.
  - *Single instance* — the socket is shared per user. Two instances that share the same `persistence.toml` also share the `<epoch>` and so would still collide on `cadre-<epoch>-<n>`; instances under different `CADRE_CONFIG_DIR`s get distinct epochs and no longer collide. The startup graveyard drain only kills *detached* sessions, so it never nukes a concurrently-running instance's live panes.
  - *Slot-name stability* — the session name follows `cadre-<epoch>-<persist_index>`: `persist_index` (stable within a run) fixed the bug where a new terminal would attach to and clone a live session as the grid reordered; the `<epoch>` fixed the cross-launch bug where a new run reattached to an unrelated fossil session of the same name on the shared socket. Across a full restart the reattach still maps by physical slot, so a persisted per-conversation token is still needed to guarantee the right agent lands in the right slot.
  - *TERM inside tmux* is `screen-256color` (+truecolor), not `xterm-ghostty`; some ghostty-specific keyboard-protocol features do not pass through tmux.
- **Alternatives considered:**
  - *dtach / abduco* — lighter, but no scrollback preservation on reattach (blank history above the input box) and an extra dependency; tmux was already installed and repaints the visible screen.
  - *An Cadre-owned detached PTY daemon* — no external dependency and full control of scrollback replay, but the most engineering and the highest risk (PTY/socket/detach edge cases).
- **Date:** 2026-06-22 (persistent sessions, phase 1)

#### Working notes (newer than the limitations above where they differ)

- Persistent agent sessions are on by default (no opt-in): whenever `tmux` is on `PATH`, each shell is wrapped in a detached tmux session so agents survive an Cadre restart and reattach live; logic lives in `src/tmux.zig`, wired through `src/shell.zig` (`Shell.spawn`) and `src/session/state.zig`. No tmux on `PATH` = direct shell, unchanged. See ADR-015. tmux session names are `cadre-<epoch>-<persist_index>`: `persist_index` is the stable per-session id (NOT the mutable grid `slot_index`) so a new terminal can't attach to/clone a live session WITHIN a run; `<epoch>` is a random per-install token (`config.Persistence.persist_epoch`, minted first launch, set via `tmux.setEpoch` before any spawn) so a new run can't reattach to a same-named fossil left on the shared socket ACROSS runs. `persist_index` is persisted per terminal (`terminal_persist_indices`) and reclaimed on restore via `claimPersistIndex` (swap keeps indices unique), so a restored terminal reattaches to ITS OWN session — restoring by grid position orphaned drift-indexed terminals and the reaper then killed them. `tmux.reapDetachedSessions` runs once at startup after reattach to drain the detached-session graveyard: attached sessions are spared, persisted (`keep`) indices are spared with a warn (missed reattach), other-epoch names are always reaped, and same-epoch names are reaped only when every restored entry carried an index (legacy files skip same-epoch reaping for one launch). Duplicate persisted resume ids are resumed once (first entry wins) to avoid forking a conversation into two terminals. Closing a terminal KILLS its tmux session (`tmux.killSession` from `despawn`; quit detaches only), and every spawn wrapper except the restore path's direct `ensureSpawnedWithDir` is FRESH (discards orphans first) — otherwise a spawn reusing a closed terminal's persist_index would `new-session -A` onto the leftover and resurrect it as an exact clone. Resume-id note: a restored `agent_session_id` is seeded with `agent_metadata_captured = true` so periodic saves keep persisting it forward instead of wiping it (it's overwritten by the live SessionStart hook / quit scrape when a fresher id arrives). The live SessionStart hook is what puts the id on disk BEFORE a reboot (a reboot SIGKILLs the process with no shutdown scrape), so Cadre auto-installs Claude's hooks at startup via `shell.ensureClaudeHookInstalled` (runs the idempotent `cadre hook claude`, which now starts from an empty settings file when none exists) before the restore spawns — resume-across-reboot no longer depends on the user having run `cadre hook claude` by hand. When a SessionStart hook captures a fresh id mid-frame, the loop re-syncs terminal entries and flushes the same frame (not one frame later) to shrink the reboot-loss window. Codex/Gemini still lack a live-capture hook (id only scraped at graceful quit), so their conversations do not survive a reboot yet. `CADRE_RESUME_CMD` is consume-once on the struct (cleared after spawn) and ALWAYS overridden per tmux session (`-e`, empty when no resume) — the tmux server globals capture the starting client's env, and an un-overridden global made every new terminal run a stale `claude --resume` (`tmux.scrubStaleGlobalEnv` at startup heals servers poisoned by older builds). Wheel-scroll is routed to tmux copy-mode (`tmux.scrollHistory`) since tmux owns the scrollback; the next keystroke cancels copy-mode (`tmux.cancelCopyMode` from `sendInput`) so the cursor returns to the prompt. Known phase-1 gaps: attention border not restored on reattach; reboot falls back to fresh/`--resume` (now reliable for Claude on macOS via the auto-installed live SessionStart id-capture hook; still bare-shell for Codex/Gemini and off-macOS); single-instance only (per-`CADRE_CONFIG_DIR` epochs are disjoint, but instances sharing one `persistence.toml` still share an epoch).

### ADR-016: Cadre-Signed Process Host for Pane Shells and Agents

- **Decision:** On macOS, every new pane shell and every `claude` launch runs under its own *host*: `cadre host <program> [args...]`, Cadre's own executable re-exec'd in place with TCC responsibility disclaimed (`responsibility_spawnattrs_setdisclaim` + `POSIX_SPAWN_SETEXEC`), which then runs the program as its child and lives exactly as long (`src/os/host.zig`). Hosts run from a versioned copy of the bundle in `~/Library/Application Support/Cadre/host/<build>/`, never from `/Applications/Cadre.app`.
- **Context:** macOS charges a process's protected-folder access (~/Documents and friends) to its *responsible process*, fixed at spawn and inherited by every descendant, including through tmux's daemonized server. Under ADR-015 every pane was therefore charged to whichever Cadre instance first started the tmux server. Once that instance quit, the kernel denied ~/Documents to every pane with no prompt and no TCC log entry; re-granting, re-signing or migrating the server only reset which instance the panes depended on (seven attempts, Oct 13-20 2026). Measured on 2026-10-20: (1) a disclaimed process is evaluated as itself, so a host running Cadre's signed binary gets Cadre's existing grant from any context; (2) a process whose binary is deleted while it runs (Claude Code's self-update does this to the running `claude`) poisons access for its whole responsible tree until that responsible process exits, with no expiry.
- **Mechanism:**
  - *Pane host:* the tmux pane command is `<host> host <shell> -l` (plus `-e CADRE_HOST=<host>`), so the shell is charged to a host that outlives any Cadre instance. The host stays in the shell's process group: zsh takes its own group for job control, `pane_current_command` still reads `zsh` at a prompt, and Ctrl+Z / `fg` work through it.
  - *Agent host:* a `claude` wrapper in the Cadre command dir (kept first on PATH by the zsh rc guard) resolves the next `claude` on PATH and execs `<host> host <claude>`, where `<host>` is the host path baked into the wrapper at startup (this Cadre's build), falling back to the pane's `$CADRE_HOST` when that is missing. The pane's `$CADRE_HOST` names the build the pane was opened with, so preferring it kept agents restarted in weeks-old panes on old host code (until 2026-12-08); shells started before ADR-016 have no `$CADRE_HOST` and reach the wrapper through a shim that calls it by path. Each agent is then its own responsible process, so a self-update that deletes its binary blocks only that agent until it exits, not its pane or other panes. Users' own `claude` functions/shims keep working because they resolve `claude` through PATH.
  - *Signals:* the host forwards HUP and TERM always (a pane's host is the session leader, the only process the kernel hangs up). INT/QUIT/USR* are forwarded only when sent from inside the pane's session (`kill -INT <host>`, e.g. a HUP shim's graceful quit). Keyboard signals already reach the child through the shared process group, and their sender is the process that wrote the key (tmux server / Cadre, another session), so forwarding them would double Ctrl+C. The host exits with the child's status, re-raising a fatal signal.
  - *Versioned copy:* `prepareHostExe` (startup, before any spawn) `ditto`s the running bundle to `host/s<size>-t<mtime>/` when that build has no copy yet, and deletes older copies that no running process executes from (`ps -Axo comm=`). A reload replaces `/Applications/Cadre.app`; hosts running from there would have their binary deleted and be poisoned. Unbundled dev builds borrow the newest existing copy; with none, panes run unhosted as before.
  - *Kept program file:* before starting its program, a host hard-links the program's file (symlinks resolved) as `~/Library/Application Support/Cadre/keep/<inode>`, one link per file shared by every host running it. The link outlives the host, since Claude Code's background agents run under a `claude daemon` parented to launchd and started from the same file; `prepareHostExe` deletes a kept file once it has no other name (npm replaced it) and `lsof` finds no process running it. `npm i -g @anthropic-ai/claude-code` (Claude Code's own auto-updater runs it) replaces the one `claude.exe` every running agent was started from, so without the link one update poisoned every agent at once, not just the one updating. With it the update removes only npm's name for the file. Programs on another volume (`/bin/zsh`) can't be linked and don't need it. Gap: a file no host launched (the daemon restarts itself onto each new version) is kept only once some agent is launched from it. Measured on 2026-12-08: tccd logs `proc_pidpath_audittoken() failed ... No such process` for a live process whose file is gone and gives sandboxd no answer, so the kernel denies with no prompt whatever the grant says; a scratch program deleted while running was denied ~/Documents, and the same program with a second link kept was not. That night agents still on 2.1.304 each re-ran the update to 2.1.337 (six reinstalls in 100 minutes), so every agent restarted in between was poisoned again.
- **Limitations:** panes started before this version stay charged to the instance that started the tmux server until they are restarted once. A `claude` launched by absolute path (bypassing PATH) runs under the pane host with nothing kept, so an update would block that pane. Agents started before the kept link stay poisoned by the next update until restarted. Codex/Gemini get no wrapper yet.
- **Alternatives considered:**
  - *One host owning the whole tmux server (`tmux -D` under it)* — simpler, but one deleted agent binary would poison every pane until the server restarts, which kills all agents.
  - *Disclaim tmux and grant it Full Disk Access* — Homebrew's tmux is ad-hoc signed, so the grant is tied to its hash and every `brew upgrade` voids it, and it grants every tmux on the system.
  - *launchd agent with `AssociatedBundleIdentifiers`* — avoids the private API but needs plist management; same per-agent poisoning problem as a single host.
- **Date:** 2026-10-20

#### Working notes

- TCC process host (ADR-016, `src/os/host.zig`): new pane shells run as `<host> host <shell> -l` and `claude` runs through a wrapper in the Cadre command dir that execs `<this run's host> host <real claude>` (the pane's `$CADRE_HOST`, the build it was opened with, is only the fallback). The host is Cadre's own binary, run from a versioned copy in `~/Library/Application Support/Cadre/host/<build>/`, re-exec'd with TCC responsibility disclaimed, so panes keep ~/Documents access after the Cadre that spawned them quits. Never delete a copy a process still runs from, and never `pgrep -x cadre | kill`: host processes are named `cadre` too (match `/Applications/Cadre.app/...` by path instead). A process whose binary is deleted while running poisons TCC for its whole responsible tree until it exits (tccd: `proc_pidpath_audittoken() failed ... No such process`, kernel: `System Policy: claude.exe(N) deny(1)`, no prompt, grants ignored); that is why each agent gets its own host, and why each host hard-links its program's file into `~/Library/Application Support/Cadre/keep/<inode>` (pruned at startup once npm replaced it and nothing runs it) (`npm i -g` replaces the one `claude.exe` all agents share). To find agents running from a deleted file: `lsof -a -p <pid> -d txt` shows a bare `/claude` instead of the full path.
