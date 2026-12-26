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

- **Source code hosting:** GitHub — URL: `https://github.com/forketyfork/architect` — CLI: `gh` — Skill: `managing-github`
- **Issue tracker:** GitHub Issues — URL: `https://github.com/forketyfork/architect/issues` — CLI: `gh issue` — Skill: `managing-github`
- **CI/CD:** GitHub Actions — config: `.github/workflows/`
- **Issue/PR linkage convention:** Reference issues in commit messages and PR descriptions using `#<issue-number>`. Use `Closes #N` or `Fixes #N` in the PR body to auto-close issues on merge.

Use the `managing-github` skill for all GitHub operations: creating issues, pull requests, fetching review threads, posting comments, and searching.

## Project Documentation

Read these before making any changes:

- `README.md` — User-facing product overview; skim for expected behavior, do not duplicate here
- `docs/ARCHITECTURE.md` — How it's built (layers, modules, dependencies)
- `docs/configuration.md` — Config shape for `config.toml` and `persistence.toml`
- `docs/development.md` — Developer setup and workflow notes

## Agent Rules

1. Read the project documentation listed above before writing any code.
2. For Zig changes, use the `zig-best-practices` skill; install it via the skill installer if not available.
3. Every new feature must have corresponding tests.
4. Do not introduce new dependencies without asking first.
5. If you change the architecture (new modules, new data flows), update `docs/ARCHITECTURE.md`.
6. Use conventional commit messages.
7. After making changes, verify the build, tests, and linting all pass (`zig build`, `zig build test`, `just lint`) before considering the task done.
8. Always update documentation alongside code changes (see Documentation Hygiene below).
9. Use `managing-github` skill for all GitHub interactions (issues, PRs, comments).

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

When creating a new feature or fix branch:
1. Always start from an up-to-date `main` branch
2. Pull the latest changes: `git checkout main && git pull origin main`
3. Create your branch from main: `git checkout -b <branch-name>`
4. Never create branches from other feature branches unless explicitly intended

This ensures PRs are based on the latest code and avoids unrelated changes in your PR.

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
- Persistent agent sessions are on by default (no opt-in): whenever `tmux` is on `PATH`, each shell is wrapped in a detached tmux session so agents survive an Cadre restart and reattach live; logic lives in `src/tmux.zig`, wired through `src/shell.zig` (`Shell.spawn`) and `src/session/state.zig`. No tmux on `PATH` = direct shell, unchanged. See ADR-015. tmux session names are `cadre-<epoch>-<persist_index>`: `persist_index` is the stable per-session id (NOT the mutable grid `slot_index`) so a new terminal can't attach to/clone a live session WITHIN a run; `<epoch>` is a random per-install token (`config.Persistence.persist_epoch`, minted first launch, set via `tmux.setEpoch` before any spawn) so a new run can't reattach to a same-named fossil left on the shared socket ACROSS runs. `persist_index` is persisted per terminal (`terminal_persist_indices`) and reclaimed on restore via `claimPersistIndex` (swap keeps indices unique), so a restored terminal reattaches to ITS OWN session — restoring by grid position orphaned drift-indexed terminals and the reaper then killed them. `tmux.reapDetachedSessions` runs once at startup after reattach to drain the detached-session graveyard: attached sessions are spared, persisted (`keep`) indices are spared with a warn (missed reattach), other-epoch names are always reaped, and same-epoch names are reaped only when every restored entry carried an index (legacy files skip same-epoch reaping for one launch). Duplicate persisted resume ids are resumed once (first entry wins) to avoid forking a conversation into two terminals. Closing a terminal KILLS its tmux session (`tmux.killSession` from `despawn`; quit detaches only), and every spawn wrapper except the restore path's direct `ensureSpawnedWithDir` is FRESH (discards orphans first) — otherwise a spawn reusing a closed terminal's persist_index would `new-session -A` onto the leftover and resurrect it as an exact clone. Resume-id note: a restored `agent_session_id` is seeded with `agent_metadata_captured = true` so periodic saves keep persisting it forward instead of wiping it (it's overwritten by the live SessionStart hook / quit scrape when a fresher id arrives). The live SessionStart hook is what puts the id on disk BEFORE a reboot (a reboot SIGKILLs the process with no shutdown scrape), so Cadre auto-installs Claude's hooks at startup via `shell.ensureClaudeHookInstalled` (runs the idempotent `cadre hook claude`, which now starts from an empty settings file when none exists) before the restore spawns — resume-across-reboot no longer depends on the user having run `cadre hook claude` by hand. When a SessionStart hook captures a fresh id mid-frame, the loop re-syncs terminal entries and flushes the same frame (not one frame later) to shrink the reboot-loss window. Codex/Gemini still lack a live-capture hook (id only scraped at graceful quit), so their conversations do not survive a reboot yet. `CADRE_RESUME_CMD` is consume-once on the struct (cleared after spawn) and ALWAYS overridden per tmux session (`-e`, empty when no resume) — the tmux server globals capture the starting client's env, and an un-overridden global made every new terminal run a stale `claude --resume` (`tmux.scrubStaleGlobalEnv` at startup heals servers poisoned by older builds). Wheel-scroll is routed to tmux copy-mode (`tmux.scrollHistory`) since tmux owns the scrollback; the next keystroke cancels copy-mode (`tmux.cancelCopyMode` from `sendInput`) so the cursor returns to the prompt. Known phase-1 gaps: attention border not restored on reattach; reboot falls back to fresh/`--resume` (now reliable for Claude on macOS via the auto-installed live SessionStart id-capture hook; still bare-shell for Codex/Gemini and off-macOS); single-instance only (per-`CADRE_CONFIG_DIR` epochs are disjoint, but instances sharing one `persistence.toml` still share an epoch).
- TCC process host (ADR-016, `src/os/host.zig`): new pane shells run as `<host> host <shell> -l` and `claude` runs through a wrapper in the Cadre command dir that execs `<this run's host> host <real claude>` (the pane's `$CADRE_HOST`, the build it was opened with, is only the fallback). The host is Cadre's own binary, run from a versioned copy in `~/Library/Application Support/Cadre/host/<build>/`, re-exec'd with TCC responsibility disclaimed, so panes keep ~/Documents access after the Cadre that spawned them quits. Never delete a copy a process still runs from, and never `pgrep -x cadre | kill`: host processes are named `cadre` too (match `/Applications/Cadre.app/...` by path instead). A process whose binary is deleted while running poisons TCC for its whole responsible tree until it exits (tccd: `proc_pidpath_audittoken() failed ... No such process`, kernel: `System Policy: claude.exe(N) deny(1)`, no prompt, grants ignored); that is why each agent gets its own host, and why each host hard-links its program's file into `~/Library/Application Support/Cadre/keep/<inode>` (pruned at startup once npm replaced it and nothing runs it) (`npm i -g` replaces the one `claude.exe` all agents share). To find agents running from a deleted file: `lsof -a -p <pid> -d txt` shows a bare `/claude` instead of the full path.
- On macOS hosts where `/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk` is arm64e-only, the Nix dev shell auto-applies a Zig 0.15.2 workaround: it points `DEVELOPER_DIR` at a fake developer dir backed by `MacOSX15.4.sdk` and installs an `xcrun` shim inside that fake developer tree so `zig build`, Ghostty's Apple SDK discovery, and unrelated tools that still invoke `/usr/bin/xcrun` keep working. Remove it once Zig's fix for https://codeberg.org/ziglang/zig/issues/31756 is no longer needed here.
- Shared UI/render utilities live in `src/geom.zig` (Rect + point containment), `src/anim/easing.zig` (easing), and `src/gfx/primitives.zig` (rounded/thick borders); reuse them instead of duplicating helpers.
- The UI overlay pipeline is centralized in `src/ui/`—`UiRoot` receives events before `main`'s switch, runs per-frame `update`, drains `UiAction`s, and renders after the scene; register new components there rather than adding more UI logic to `main.zig`.
- Reusable marquee text rendering lives in `src/ui/components/marquee_label.zig`; use it instead of re-implementing scroll logic.
- Cursor rendering: set the cursor's background color during the per-cell background pass and render the glyph on top; avoid drawing a separate cursor rectangle after text rendering, which hides the underlying glyph.
- ghostty-vt defaults: `Terminal.Options.max_scrollback` is 10_000 bytes and `0` disables scrollback entirely; set it explicitly when you expect deeper history. Ghostty's app sets 10 MB via `scrollback-limit` in Config.zig; upstream currently doesn't support unlimited scrollback. Use bytes, not lines, when sizing scrollback.

## Architecture Invariants (agent instructions)
- Route UI input/rendering through `UiRoot` only; do not add new UI event branches or rendering in `main.zig` or `renderer.zig`.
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
- Session teardown can run twice on error paths (errdefer plus outer defer). Keep `SessionState.deinit` idempotent: destroy textures/fonts/watchers, then null pointers and reset flags; in `main.zig` only deinit sessions that were actually constructed.
- Running `rg` over the whole $HOME on macOS hits protected directories and can hang/time out; narrow searches to the repo, `/etc`, or specific config paths to avoid permission noise and delays.
- Do not keep TOML parser-owned maps after `result.deinit()`: duplicate keys and values into your own storage before freeing the parser arena, or later iteration will segfault.
- `std.mem.span` rejects `[:0]const u8` slices; use `std.mem.sliceTo(ptr, 0)` for `[:0]const u8`, and use `std.mem.span` for `[*c]const u8`/`[*:0]const u8` C pointers.
- When copying persisted maps (e.g., `[terminals]`), duplicate both key and value slices; borrowing the parser's backing memory causes use-after-free crashes.
- Terminal cwd persistence is currently macOS-only; other platforms skip saving/restoring terminals to avoid stale directories until cross-platform cwd tracking is implemented.
- xev process watchers keep a pointer to the provided userdata; if you reuse a shared struct for multiple spawns, a late callback can read updated fields and wrongly mark a new session dead. Allocate a per-watcher context, free it on teardown or after the callback, and bump a generation counter on spawn/despawn to ignore stale events.
- Restart buttons should only render when a session is both `spawned` and `dead`; broader checks can surface controls for never-spawned slots.
- Native AppKit views over the SDL window (the composer's NSTextView, `ui/components/composer_view.zig`) draw ABOVE every SDL overlay. AppKit hit-tests clicks on them, so SDL sees no mouse-down there, while SDL still sees every key first (KEY_DOWN; TEXT_INPUT only while SDL text input is on). A native text view must therefore stop SDL text input while it has focus (or keys type twice), hide when a higher-z component covers it (`UiRoot.hitTestAbove`), and hand text input back to overlays with their own field (`UiHost.text_entry_open`). SDL builds no Edit menu, so Cmd+C/X/V/A/Z reach a native view only by being routed explicitly.
- In full view and on the focused grid tile the composer sits on Claude Code's own input box, which `app/prompt_box.zig` finds by its look on the screen: a rule row, rows starting with "❯", a rule row (`SessionUiInfo.prompt_box`, for every pane where Claude is live). `composer.surfaceOf` must lay a pane's rows out exactly as `renderer.renderSessionContent` draws them (`pane_frame.contentOf`, the grid font's cell), or the box lands off the prompt row. The terminal's rules, prompt mark and status lines stay the terminal's own; only the text area is the native view, and `renderer.liftPromptRows` moves the top rule and mark up when a draft grows. If a Claude Code release draws its prompt differently the box is never found and the composer falls back to docking under the terminal, with a strip on every Claude tile (`ComposerComponent.fallbackDock`): fix `classify`/`locate` and their fixtures, not the fallback. No box on screen is normal while a dialog is up, so the composer hides then and keys must reach the terminal. The box is opaque, so it must never sit over text in Claude's own input unasked: `PromptBox.typed` (default-coloured, undimmed text right of the mark, or a second row) makes the composer step aside (`ComposerComponent.off`) until that input is empty. Stepping aside gives the keyboard to the terminal at once, and coming back must ask for it again (`came_back`): a box that hides and shows again is focused by the show, but one that comes back mid-slide never hid, which is the usual case for text that is in Claude's input for a moment only (a quick entry's paste, sent at once). Keys routed to the terminal from an empty box put text there: plain ↑ from an empty box is the box's own history (`ComposerComponent.historyKey`, from Claude's `~/.claude/history.jsonl` via `app/prompt_history.zig`, keyed by `SessionUiInfo.claude_session`; ↑/↓ then walk it while the box shows a recalled prompt unedited), and only with nothing on record does ↑ reach Claude, which recalls into its own input. Attached images are the exception: an input holding only Claude's `[Image #N]` tokens is not `typed` but has a `PromptBox.lead` (their cells), and the box starts right of them (`inlineRect`, `PromptLift.lead`); if a Claude Code release words the token differently the composer just steps aside again, so fix `prompt_box.imageLead`. Claude Code's footer list (its background agents, "Enter to view · x to stop") takes Claude's keyboard on ↓/← from an empty input, which the composer passes through; a paste and Return sent then are dropped or drive that list, so `PromptBox.away` (Claude's `❯` starting a row under the box) makes the composer step aside, and the toggle can't override it. While Claude takes a pasted image in, it folds its status lines into one "Pasting…" row, which drops its input box a row and brings it back; `ComposerComponent.steady` holds the box still through that (`PromptBox.drop`, set by the composer only), and `renderer.liftPromptRows` draws the terminal's rows around it as if the input hadn't moved.
- Grid display order = `SessionState.order_seq` (formerly `spawn_seq`: a monotonic counter assigned at first spawn, renumbered by drag-reorder via `session_state.mintOrderSeqBlock`, kept across in-place restarts, cleared on close), enforced by `compactSessions` in `src/app/runtime.zig`. `applyReorder` commits a user reorder by renumbering `order_seq` and delegating the physical permutation to `compactSessions` — never permute `sessions`/`views`/`render_cache` directly, and never order the grid by `id`/`persist_index` — those recycle a closed terminal's struct index, so sorting by them scrambles the visible order after close+⌘N.
- Grid tiles are not all one size: users drag the lines between them. Every tile rect and tile hit test comes from `GridLines` (`grid_layout.zig`: `Window.gridLines()`, `UiHost.lines`, `layout.Sizes.grid(i)`); never compute `render / cols` at a call site. Change the grid's shape with `GridLayout.setShape`, never by assigning `grid.cols`/`grid.rows`: that skips the shape's remembered lines (and `lines()` then falls back to even ones).
- Where a pane's rows start and how many fit comes from `render/pane_frame.zig` (name bar on top, rows under it), for PTY sizing, drawing, mouse hits and the composer alike; never add a padding of your own at a call site.
- Grid PTY sizing and grid rendering must use the SAME cell. `layout.calculateTerminalSizes` takes `grid_cell_w`/`grid_cell_h` (the grid font's native cell, the same one the renderer draws at `grid_render_scale = 1.0`) — do not size the grid PTY from `base_font.cell × scale_factor`, or the PTY gets more rows/cols than the renderer fits and grid tiles clip the status line / right edge. Pass `grid_font.cell_width`/`grid_font.cell_height` through `applyTerminalLayout*`/`computeTerminalSizes`.
- Quick entry (double-tap Option from any app; on when `[quick_entry] directory` is set): `platform/macos_hotkey.zig` (the monitors and `DoubleTap`), `platform/macos_quick_panel.zig` (the box: a floating non-activating NSPanel near the bottom of the pointer's screen, NOT part of any SDL window or `UiRoot`; it reports Return/Esc through `quick_panel.take`, polled by the frame loop), `App.openQuickEntry` / `handleQuickPanel` / `quickEntryFor` and `Window.startQuickAgent` / `tickQuickEntry` / `submitQuickEntry` / `cancelQuickEntry` in `app/runtime.zig` (`Window.quick`). Cadre is not brought forward until the text is sent. Its Claude boots in a terminal spawned HIDDEN (parked off-grid like Cmd+J), so no tile moves and no PTY resizes until Return moves it into a window of its own (`App.openQuickEntryWindow`, the drag-out path; `Window.quick` moves with it; at `max_windows` it is revealed in the grid instead); the panel has a menu of where the entry goes (a borderless button that pops up an `NSMenu`, also opened by Tab from the text, plus a name field shown for "New agent"): `App.openQuickEntry` lists every terminal an agent has named, in any window (the hidden switcher's and Dispatch's order, `quick_panel.agentLessThan`; by `SessionState.title` alone, not `claude_title_live`, which an attach pane never has), and starts on `defaultQuickAgent`: the last entry's agent (`App.quick_last`, in memory only), else the one named `brobro-random`, if `agentInForeground` (the name outlives a Claude that exited). An entry for a running agent is `reused` (Esc leaves it, a visible one gets `showFull` instead of a window move, no skill typed). With none to start on, `Window.startQuickAgent` starts `claude --name brobro-random` at once (`freeAgentName` numbers a taken name: `-2`, `-3`, across every folder and case aside, since Dispatch tells a folder's agents apart by name alone) through `resume_cmd` (run by the shell's rc), never typed into the PTY. The pick comes back with Return (`quick_panel.Target`), and `App.quickEntryFor` moves the entry when it isn't the one the panel came up for: the Claude started ahead is closed, and another agent's window takes `Window.quick`, or a new Claude is started under the name written (`quick_panel.agentName` keeps only what is safe in the shell command). The panel is drawn in Liquid Glass (`NSGlassEffectView`, macOS 26) or the HUD material, which only the window server composites: to see its layout without the screen, render it off screen with `cacheDisplayInRect:toBitmapImageRep:` from a copy of the file with the glass swapped for a flat colour; its first text goes as `/brobro random ` TYPED (the skill's mode for quick questions), then the text as a bracketed paste: Claude Code folds a long paste into `[Pasted text #N]` and then runs no command at its start (checked on 2.1.304). Sent while Chrome is frontmost with Dispatch installed (`hotkey.dispatchable`), there is no window move: the terminal stays hidden and, once the text has gone (Claude is up and named by then, and Dispatch looks agents up by name), `hotkey.handToDispatch` runs `host.sh --open <persist_index>` on a thread, and on its exit 2 Control+Shift+D posted to Chrome's pid alone (`CGEventPostToPid`, Dispatch's `_execute_action` shortcut; Chrome opens a side panel only for a user's key or click). The name is the terminal's `SessionState.title` (Claude puts the name in the terminal title, which is where Cadre reads agent names; it survives a Cadre restart). Esc closes that terminal directly, not through `despawnSessionAtIndex` (nothing for Cmd+Shift+T, no reflow), and must clear `hidden` itself: `SessionState.despawn` leaves it set, and the next terminal in that slot would be born hidden. Keys typed in the panel must never reach a terminal: SDL still turns them into key events (window id 0 while the panel has the keyboard, dropped by `App.dispatchEvent`), `quick_panel.swallowsKey` drops them all while the panel is up, and it drops the key-up of the Esc that closed it, which SDL can report against the Cadre window that got the keyboard back (the runtime sends a bare Esc key-up to the shell). An NSPanel hides when its app is not active unless `setHidesOnDeactivate:NO`, and a borderless one can't have the keyboard unless `canBecomeKeyWindow` is overridden. The text is pasted once `prompt_box.onScreen` has held for `quick_entry_settle_ms`. It is `onScreen`, not `find`, on purpose: Claude Code 2.1.304 pins its input box to the bottom of the pane in its full-screen layout, but when it starts in the classic layout instead (always in a bare pty; seen once in seven starts in a tmux pane, cause unknown) the box sits right under the banner, at the top of a tall screen and above the 30 rows `find` looks at. The composer does not find the box there either, and docks after its 3 s fallback. To test without the keyboard, drive `App.openQuickEntry` and the panel's delegate functions from a throwaway patch in a hidden instance, with the panel's `orderFrontRegardless`/`makeKeyWindow` and `hotkey.bringForward` skipped (they take the screen and the keyboard), or post `flagsChanged` NSEvents to the app's own queue (`postEvent:atStart:`, which runs the local monitor). For the routing alone no real Claude is needed: point the patch's command at a script that prints Claude's title (`ESC ] 0 ; ✳ <name> BEL`) and an input box (a rule, `❯ `, a rule) and then execs a binary named `claude` that echoes its input (`agentInForeground` goes by the process name), and read the panes with `tmux capture-pane`. The panel's own controls can be run off screen in a small executable built from a copy of `macos_quick_panel.zig` with the two ordering calls taken out. Never synthesize system-wide Option taps: Claude Desktop answers the same double tap.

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
