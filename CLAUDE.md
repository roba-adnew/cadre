# CLAUDE.md (symlinked as AGENTS.md)

[Canonical file: `CLAUDE.md`. Keep `AGENTS.md` as a symlink to `CLAUDE.md`.]

## Project

**Name:** Cadre
**Description:** A terminal multiplexer and AI-assisted coding environment built on SDL3 and Zig. Cadre lets developers run multiple terminal sessions in a tiled layout, annotate diffs, and integrate Claude agents directly into their workflow.
**Stack:** Zig 0.15, SDL3, ghostty-vt (terminal emulation), Nix dev shell, `just` task runner
**Status:** Active development

## Build & Run

```bash
# Worktree bootstrap (run in a fresh worktree)
just setup   # pre-caches the ghostty-vt tarball; skip if already cached

# Environment activation
nix develop  # or: direnv allow
#
# Minimal host prerequisites:
# - Nix with flakes enabled (or direnv + nix-direnv)
# - macOS (primary platform; Linux support is partial)

# Build
zig build

# Run
zig build run

# Test
zig build test

# Type check
N/A  # Zig build covers type checking

# Lint
just lint

# Format check
zig fmt --check src/
```

## Infrastructure

- **Source code hosting:** GitHub, CLI `gh`. Daily work lives in the fork `https://github.com/roba-adnew/cadre` (remote `fork`); upstream is `https://github.com/forketyfork/architect` (remote `origin`). Pass `-R <owner>/<repo>` to `gh` to name the repo you mean.
- **Issue tracker:** upstream's GitHub Issues only; the fork has issues turned off.
- **CI/CD:** GitHub Actions, config in `.github/workflows/`. It builds `main` and pull requests to `main`, so a push to `local` is not checked: run the checks yourself.
- **Issue/PR linkage convention (upstream pull requests):** reference issues as `#<issue-number>`; `Closes #N` or `Fixes #N` in the PR body auto-closes them on merge.

## Project Documentation

Read these before making any changes:

- `README.md` — User-facing product overview; skim for expected behavior, do not duplicate here
- `docs/ARCHITECTURE.md` — How it's built (layers, modules, dependencies)
- `docs/configuration.md` — Config shape for `config.toml` and `persistence.toml`
- `docs/development.md` — Developer setup and workflow notes

## Agent Rules

1. Read the project documentation listed above before writing any code.
2. For Zig changes, follow Coding Conventions and Zig Language Gotchas below.
3. Every new feature must have corresponding tests.
4. Do not introduce new dependencies without asking first.
5. If you change the architecture (new modules, new data flows), update `docs/ARCHITECTURE.md`.
6. Use conventional commit messages.
7. After making changes, verify the build, tests, and linting all pass (`zig build`, `zig build test`, `just lint`) before considering the task done.
8. Always update documentation alongside code changes (see Documentation Hygiene below).
9. Use `gh` for GitHub interactions (issues, PRs, comments). Push to `fork` only; `origin` is upstream.

## Observability

### What the agent can do independently

- Run tests and see output: `zig build test` (the full suite runs in seconds; a test that waits on a reply it never gets must fail, not block: see `replyPipe` in `src/vt_stream.zig`)
- Ask the running app what is open: `cadre state` from any Cadre terminal (JSON: windows, view mode, composer, voice switches, and every terminal in grid order with its `CADRE_SESSION_ID`, name, hidden flag, cwd and tmux session); MCP clients get the same from `cadre-mcp`'s `list_sessions`. For a hidden test instance, set its `XDG_RUNTIME_DIR` and run that instance's own helper (`$XDG_RUNTIME_DIR/cadre/bin/cadre state`)
- See what a window draws: `cadre snapshot [window]` saves its next frame as a PNG and prints the path; open it with Read. No Screen Recording prompt (Cadre reads back its own frame), so it works on a hidden test instance unannounced. The composer's native text view and the quick entry panel are not in it
- Build and check for compiler errors: `zig build`
- Run linting: `just lint`
- Search repo: `rg`/`fd`

### What requires developer assistance

- Judging whether a frame looks right, and anything drawn by native AppKit views (the composer's text, the quick entry panel): `cadre snapshot` shows SDL's drawing only
- Terminal emulation behavior — developer provides screen recordings or descriptions

### Debug mode

- `zig build -Doptimize=Debug` for debug builds (default)
- Add `std.log` calls at the relevant site; logs appear on stderr during `zig build run`

## Coding Conventions

- Favor self-documenting code; keep comments minimal and meaningful.
- Default to ASCII unless the file already uses non-ASCII.
- **Error handling**: Always handle errors explicitly—propagate, recover, or log. Never use bare `catch {}` or `catch unreachable`. Even for "impossible" failures like action queue appends, log them:
  ```zig
  // WRONG: silently swallows the error
  actions.append(.SomeAction) catch {};

  // CORRECT: log the error for debugging
  actions.append(.SomeAction) catch |err| {
      log.warn("failed to queue action: {}", .{err});
  };
  ```
- Run `zig fmt src/` (or `zig fmt` on touched Zig files) before wrapping up changes.
- Avoid destructive git commands and do not revert user changes.

## Git Workflow

- Daily work is on `local`, the branch the installed app is built from, pushed to the fork: `git push fork local`. `origin` is upstream: fetch from it only.
- Branch a feature or fix from `local` and land it back on `local`. `main` follows upstream and lacks the fork's work.
- A new worktree may start from `origin/main` instead: check with `git log -1` before editing.
- Only for a pull request to upstream: branch from an up-to-date `origin/main`, push the branch to `fork`, and open the PR from there.

**Working in git worktrees:**
If you are executing in a git worktree, stay within that worktree and do not attempt to access the root repository directory. All your work should remain in the worktree's local directory structure.

## SDL3 Usage Notes

### Window-close handling on macOS
- When you handle Cmd+W yourself, set `SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE` to `"0"` so SDL does not emit `SDL_EVENT_QUIT` and bypass your custom close logic.

### Adding New SDL3 Key Codes
When adding references to SDL3 key codes (SDLK_*) or other SDL constants, always add them to `src/c.zig` first instead of searching the web for their values. SDL3 constants are exposed through the c_import and must be explicitly re-exported in c.zig to be accessible throughout the codebase.

**Pattern:**
```zig
// In src/c.zig, after existing SDLK_* exports:
pub const SDLK_NEWKEY = c_import.SDLK_NEWKEY;
```

This applies to all SDL3 constants: key codes (SDLK_*), modifier flags (SDL_KMOD_*), event types (SDL_EVENT_*), etc.

## Zig Language Gotchas

### Type Inference with Builtin Functions
**Problem:** Zig's builtin functions like `@min`, `@max`, and `@clamp` infer result types from their operands. When both operands include small comptime constants, the result type can be unexpectedly narrow. If subsequent arithmetic also uses comptime constants, the entire expression stays in the narrow type and can overflow.

**Example Bug:**
```zig
const GRID_COLS = 3;  // comptime_int (not usize!)
const GRID_ROWS = 3;

// @min infers u2 from the comptime constant (GRID_COLS - 1 = 2)
const grid_col = @min(@as(usize, col_index), GRID_COLS - 1);  // u2
const grid_row = @min(@as(usize, row_index), GRID_ROWS - 1);  // u2

// WRONG: entire expression stays u2 because GRID_COLS is comptime_int
const result = grid_row * GRID_COLS + grid_col;
// 1 * 3 + 2 = 5, but u2 max is 3 → panic in debug, wraps to 1 in release!
```

**Solution:** Use explicit `: usize` annotation to force the result type:
```zig
const GRID_COLS = 3;
const GRID_ROWS = 3;

// Explicit usize annotation prevents narrow type inference
const grid_col: usize = @min(@as(usize, col_index), @as(usize, GRID_COLS - 1));
const grid_row: usize = @min(@as(usize, row_index), @as(usize, GRID_ROWS - 1));
const result = grid_row * GRID_COLS + grid_col;  // usize, works correctly
```

**When to be careful:**
- Using `@min`, `@max`, `@clamp` with comptime integer literals or constants
- Subsequent arithmetic with comptime constants (they peer-resolve with narrow types)
- Index calculations for grids or arrays

**General rule:** When calculating indices or sizes, add explicit `: usize` type annotations to `@min`/`@max` results.

### Naming collisions in large render functions
- When hoisting shared locals (e.g., `cursor`) to wider scopes inside long functions, avoid re-declaring them later with the same name. Zig treats this as shadowing and fails compilation. Prefer a single binding per logical value or choose distinct names for nested scopes to prevent "local constant shadows" errors.

### Zig 0.15 collection API differences
- `std.ArrayList(T)`: Zig 0.15 only provides `initCapacity(allocator, n)`, not `init()`. When initializing, use a reasonable capacity estimate (e.g., 8 or 16) rather than 0—`initCapacity(allocator, 0)` still allocates and is wasteful. For truly lazy allocation, use `.empty` and pass the allocator on each operation. Methods like `append` require the allocator argument (`list.append(allocator, item)`).
- `std.fmt.allocPrintZ` is unavailable; create a null-terminated buffer manually: allocate `len+1`, copy bytes, set the last byte to 0, and slice as `buf[0..len :0]`.
- For writers, `toml.serialize` expects `*std.Io.Writer`. Use `std.Io.Writer.Allocating.init(allocator)` (or `initCapacity`) and pass `&writer.writer`; read bytes with `writer.written()`.

### Loop boundary conditions
When iterating over slices with index arithmetic, use `< len` not `<= len`:
```zig
// WRONG: iterates one past the end, causing unnecessary work or out-of-bounds
while (pos <= slice.len) { ... }

// CORRECT: stops at the last valid position
while (pos < slice.len) { ... }
```
The `<= len` pattern is only correct when `pos` represents a position *after* processing (e.g., `slice[0..pos]` as a "processed so far" marker).

## Documentation Hygiene (REQUIRED)
- **ALWAYS** update documentation when making changes. This is not optional.
- Update `README.md` for any user-facing changes: new features, configuration options, keyboard shortcuts, or behavior changes.
- Update `docs/ARCHITECTURE.md` when adding new components, modules, or changing the system structure.
- Update `docs/configuration.md` when adding, removing, or changing configuration options in `config.toml` or `persistence.toml`.
- Keep this `CLAUDE.md` aligned when workflows or automation expectations change.
- Documentation updates should be part of the same PR as the code changes.

## Repo Notes
- Cadre is a Zig app using the ghostty-vt dependency fetched via the Zig package manager; avoid reintroducing a checked-out `ghostty/` path assumption.
- User config lives in `~/.config/cadre/config.toml`. Maintain compatibility or add migrations when changing config shape.
- `just` commands mirror zig builds (`just build`, `just run`, `just test`, `just ci`); use them when adjusting CI scripts or docs.
- Shells spawn as login shells (`zsh -l`), so login profiles (`/etc/zprofile`, `~/.zprofile`) are sourced; nix-darwin `environment.shellAliases` end up in the generated `/etc/zprofile`, which is the place to check when aliases or env values are missing inside Cadre.
- Persistent agent sessions (`src/tmux.zig`, on whenever `tmux` is on `PATH`): a pane's tmux session is named `cadre-<epoch>-<persist_index>`; key it by the stable `persist_index`, and spawn every new terminal FRESH (restore alone calls `ensureSpawnedWithDir` directly), so each terminal gets a session of its own. Closing a terminal kills its tmux session, quitting only detaches. Before touching spawn, close, restore, resume ids, the reaper or wheel-scroll, read the working notes under ADR-015 in `docs/ARCHITECTURE.md`.
- TCC process host (`src/os/host.zig`): panes and agents run under `cadre host` processes, also named `cadre`, so pick the app to quit by its path (`/Applications/Cadre.app/...`). Keep every copy in `~/Library/Application Support/Cadre/host/` and `keep/` while a process runs from it: its whole process tree needs the file for access to ~/Documents. Read ADR-016 and its working notes in `docs/ARCHITECTURE.md` first.
- On macOS hosts where `/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk` is arm64e-only, the Nix dev shell auto-applies a Zig 0.15.2 workaround: it points `DEVELOPER_DIR` at a fake developer dir backed by `MacOSX15.4.sdk` and installs an `xcrun` shim inside that fake developer tree so `zig build`, Ghostty's Apple SDK discovery, and unrelated tools that still invoke `/usr/bin/xcrun` keep working. Remove it once Zig's fix for https://codeberg.org/ziglang/zig/issues/31756 is no longer needed here.
- Shared UI/render utilities live in `src/geom.zig` (Rect + point containment), `src/anim/easing.zig` (easing), and `src/gfx/primitives.zig` (rounded/thick borders); reuse them instead of duplicating helpers.
- The UI overlay pipeline is centralized in `src/ui/`—`UiRoot` receives events before the event switch in `src/app/runtime.zig`, runs per-frame `update`, drains `UiAction`s, and renders after the scene; register new components there rather than adding more UI logic to `runtime.zig`.
- Cursor rendering: set the cursor's background color during the per-cell background pass and render the glyph on top; avoid drawing a separate cursor rectangle after text rendering, which hides the underlying glyph.
- ghostty-vt defaults: `Terminal.Options.max_scrollback` is 10_000 bytes and `0` disables scrollback entirely; set it explicitly when you expect deeper history. Ghostty's app sets 10 MB via `scrollback-limit` in Config.zig; upstream currently doesn't support unlimited scrollback. Use bytes, not lines, when sizing scrollback.

## Architecture Invariants (agent instructions)
- Route UI input/rendering through `UiRoot` only; do not add new UI event branches or rendering in `app/runtime.zig` or `renderer.zig`.
- Keep scene rendering (`renderer.zig`) focused on terminals/scene overlays; UI components belong in `src/ui/components/` and render after `renderer.render(...)`.
- Do not store UI state or UI textures in session structs or `app_state.zig`; UI state must live inside UI components or UI-managed assets.
- Add new UI features by registering components with `UiRoot`; never bypass `UiAction` for UI→app mutations.
- When a UI component moves into a new visible state (modals expanding, toasts appearing, gesture indicators starting), use `src/ui/first_frame_guard.zig`: call `markTransition()` when the state flips and `markDrawn()` at the end of the first render; have `wantsFrame` return `guard.wantsFrame()` so the main loop renders immediately even under idle throttling.
- Restored terminals use `SessionState.ensureSpawnedWithDir` to launch shells already in the target directory; changing cwd of a live shell is not supported—spawn or restart with the desired path.

## Rendering & Unicode Notes
- Only read `cell.content.codepoint` when `content_tag == .codepoint`; palette-only or non-text cells should render as empty. Misreading other tags produces spurious replacement glyphs.
- Sanitize incoming codepoints before shaping: replace surrogates or values above `0x10_FFFF` with U+FFFD to prevent `utf8CodepointSequenceLength` errors from malformed TTY/OSC output.

## Known Pitfalls
- A Cadre whose windows are all covered must still run its frame loop: control requests (Dispatch, `cadre-mcp`) are only answered there. `platform/macos_app_nap.zig` holds an `NSProcessInfo` activity for that; without it macOS napped Cadre a minute after it was covered (every thread at priority 4) and a spawn waited 14 s for the window to be shown. To see after the fact whether Cadre napped: `/usr/bin/log show --predicate 'subsystem == "com.apple.runningboard" AND eventMessage CONTAINS "Set AppNap state" AND eventMessage CONTAINS "com.forketyfork.cadre"'` (`active:Y` is napping), or `ps -M -p <pid>` for the live thread priorities.
- Session teardown can run twice on error paths (errdefer plus outer defer). Keep `SessionState.deinit` idempotent: destroy textures/fonts/watchers, then null pointers and reset flags; in `app/runtime.zig` only deinit sessions that were actually constructed.
- Running `rg` over the whole $HOME on macOS hits protected directories and can hang/time out; narrow searches to the repo, `/etc`, or specific config paths to avoid permission noise and delays.
- Do not keep TOML parser-owned maps after `result.deinit()`: duplicate keys and values into your own storage before freeing the parser arena, or later iteration will segfault.
- `std.mem.span` rejects `[:0]const u8` slices; use `std.mem.sliceTo(ptr, 0)` for `[:0]const u8`, and use `std.mem.span` for `[*c]const u8`/`[*:0]const u8` C pointers.
- When copying persisted maps (e.g., `[terminals]`), duplicate both key and value slices; borrowing the parser's backing memory causes use-after-free crashes.
- Terminal cwd persistence is currently macOS-only; other platforms skip saving/restoring terminals to avoid stale directories until cross-platform cwd tracking is implemented.
- xev process watchers keep a pointer to the provided userdata; if you reuse a shared struct for multiple spawns, a late callback can read updated fields and wrongly mark a new session dead. Allocate a per-watcher context, free it on teardown or after the callback, and bump a generation counter on spawn/despawn to ignore stale events.
- Restart buttons should only render when a session is both `spawned` and `dead`; broader checks can surface controls for never-spawned slots.
- Native AppKit views over the SDL window (the composer's NSTextView, `ui/components/composer_view.zig`) draw ABOVE every SDL overlay. AppKit hit-tests clicks on them, so SDL sees no mouse-down there, while SDL still sees every key first (KEY_DOWN; TEXT_INPUT only while SDL text input is on). A native text view must therefore stop SDL text input while it has focus (or keys type twice), hide when a higher-z component covers it (`UiRoot.hitTestAbove`), and hand text input back to overlays with their own field (`UiHost.text_entry_open`). SDL builds no Edit menu, so Cmd+C/X/V/A/Z reach a native view only by being routed explicitly.
- The composer sits on Claude Code's own input box, found by its look (`app/prompt_box.zig`). If a Claude Code release changes that look, fix `classify`/`locate` and their fixtures; keep `composer.surfaceOf` laying rows out exactly as `renderer.renderSessionContent` does; the box steps aside while Claude's own input holds text. Focus, history, image and footer-list rules: working notes under "Composer Input Path" in `docs/ARCHITECTURE.md`.
- Grid display order = `SessionState.order_seq` (formerly `spawn_seq`: a monotonic counter assigned at first spawn, renumbered by drag-reorder via `session_state.mintOrderSeqBlock`, kept across in-place restarts, cleared on close), enforced by `compactSessions` in `src/app/runtime.zig`. `applyReorder` commits a user reorder by renumbering `order_seq` and delegating the physical permutation to `compactSessions` — never permute `sessions`/`views`/`render_cache` directly, and never order the grid by `id`/`persist_index` — those recycle a closed terminal's struct index, so sorting by them scrambles the visible order after close+⌘N.
- Grid tiles are not all one size: users drag the lines between them. Every tile rect and tile hit test comes from `GridLines` (`grid_layout.zig`: `Window.gridLines()`, `UiHost.lines`, `layout.Sizes.grid(i)`); never compute `render / cols` at a call site. Change the grid's shape with `GridLayout.setShape`, never by assigning `grid.cols`/`grid.rows`: that skips the shape's remembered lines (and `lines()` then falls back to even ones).
- Where a pane's rows start and how many fit comes from `render/pane_frame.zig` (name bar on top, rows under it), for PTY sizing, drawing, mouse hits and the composer alike; never add a padding of your own at a call site.
- Grid PTY sizing and grid rendering must use the SAME cell. `layout.calculateTerminalSizes` takes `grid_cell_w`/`grid_cell_h` (the grid font's native cell, the same one the renderer draws at `grid_render_scale = 1.0`) — do not size the grid PTY from `base_font.cell × scale_factor`, or the PTY gets more rows/cols than the renderer fits and grid tiles clip the status line / right edge. Pass `grid_font.cell_width`/`grid_font.cell_height` through `applyTerminalLayout*`/`computeTerminalSizes`.
- Quick entry (double-tap Option; `platform/macos_hotkey.zig`, `platform/macos_quick_panel.zig`, `App.openQuickEntry`): keys typed in the panel stay in the panel, its Claude stays in a hidden terminal until Return, and cancelling clears `hidden` itself. Test it with events inside a hidden instance (Claude Desktop answers system-wide Option taps too). Flow, pitfalls and test recipes: "Quick Entry Path" and its working notes in `docs/ARCHITECTURE.md`.

## Claude Socket Hook
- The app creates `${XDG_RUNTIME_DIR:-/tmp}/cadre_notify_<configkey>.sock` (`<configkey>` = hash of the config dir — STABLE across restarts so tmux-reattached panes' baked-in `CADRE_NOTIFY_SOCK` stays valid; per-`CADRE_CONFIG_DIR` instances get disjoint sockets) and sets `CADRE_SESSION_ID`/`CADRE_NOTIFY_SOCK` for each shell. `CADRE_SESSION_ID` equals the terminal's `persist_index` — stable across restarts — so hooks from reattached agents attribute to the right terminal.
- Send a single JSON line to signal UI states: `{"session":N,"state":"start"|"awaiting_approval"|"done"}` (N = the `CADRE_SESSION_ID` value). The helper `scripts/cadre_notify.py` is available if needed.
- Story notifications use the same socket: `{"session":N,"type":"story","path":"/absolute/path/to/story.md"}`. The `cadre story <file>` subcommand sends this automatically.

## Done? Share
- Provide a concise summary of edits, test/build outcomes, and documentation updates.
- Suggest logical next steps only when they add value.

## Shared guidance

Shared parts from `~/.claude/parts/`, kept in one place for every repo that uses them:

@~/.claude/parts/building-the-product.md
@~/.claude/parts/build-trust.md
@~/.claude/parts/mac-apps.md
@~/.claude/parts/running-on-its-own.md
@~/.claude/parts/other-peoples-programs.md
