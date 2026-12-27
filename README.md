# Cadre

[![Build status](https://github.com/forketyfork/architect/actions/workflows/build.yml/badge.svg)](https://github.com/forketyfork/architect/actions/workflows/build.yml)
[![MIT License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/language-Zig-orange.svg)](https://ziglang.org/)

https://github.com/user-attachments/assets/a4e28a63-557a-44f3-9bae-47b2fd0a5dc6

A terminal built for multi-agent AI coding workflows. Run Claude Code, Codex, or Gemini in parallel and see at a glance which agents need your attention. See more in [my article](https://forketyfork.github.io/blog/2026/01/21/running-4-ai-coding-agents-at-once-the-terminal-i-built-to-keep-up/).

Built on [ghostty-vt](https://github.com/ghostty-org/ghostty) for terminal emulation and SDL3 for rendering.

## Why Cadre?

Running multiple AI coding agents is the new normal. But existing terminals weren't built for this:

- **Agents sit idle** waiting for approval while you're focused elsewhere
- **Context switching** between tmux panes or tabs kills your flow
- **No visibility** into which agent needs attention right now

Cadre solves this with a grid view that keeps all your agents visible, with **status-aware highlighting** that shows you instantly when an agent is awaiting approval or has completed its task.

> [!WARNING]
> **This project is in the early stages of development. Use at your own risk.**
>
> The application is experimental and may have bugs, stability issues, or unexpected behavior.

## Features

### Agent-Focused
- **Composer** — while Claude Code runs in the focused pane, a real macOS text box takes the place of Claude's input. In full view and on the focused grid tile it sits exactly on Claude's own input box, in the terminal's font and colours, so the pane looks as Claude drew it (the rules, the `❯` and the status lines are still Claude's): the terminal keeps all its rows, and a draft longer than one line grows upward over the conversation's last rows, up to 40% of the pane's rows. In the grid, a tile's unsent draft stays written on its prompt line (its first line) while the box is on another tile, and clicking a tile moves the box there. A small toggle on the rule under the box turns the composer off, for typing into Claude's own input (to browse its `/` and `@` menus), and on again; its icon says which input has your keys: a pencil for the composer, a `>_` prompt (in the accent colour) for Claude's own; the box slides away off the bottom of its pane and slides back up, as a lighter card, so you can see which way it went (no slide with `[ui] enable_animations = false`). Off never carries over: another pane, or the same one after a dialog or a change of view, starts with the composer showing. The composer also steps aside by itself while Claude's own input holds text (something typed or pasted there), since the box would hide it, and comes back once that input is empty; the toggle puts it over the text anyway. It also steps aside while Claude's keyboard is on the agent list under its input (reached with ↓ or ← from an empty box; Claude shows "Enter to view · x to stop" there), since text and Enter sent then would open or stop an agent instead of reaching Claude; Esc, or ↑ past the top of the list, puts Claude's keyboard back on its input and the composer returns. Left of the toggle sits a microphone, that terminal's own switch for voice readout of Claude's replies when that is installed (`~/.claude/tts/` exists): crossed out in red while that terminal is muted (`~/.claude/tts/muted/<CADRE_SESSION_ID>` exists), crossed out in grey while voice is off everywhere. Switching a terminal on lets it talk even while voice is off everywhere (`~/.claude/tts/unmuted/<CADRE_SESSION_ID>`). The voice pill in the top-right strip shows on while any terminal talks, and off (crossed out in red) only when every terminal is quiet; clicking it switches every terminal at once (off: `~/.claude/tts/off`, dropping every `unmuted/*`; on: removes `off` and every `muted/*`). A `touch`/`rm` of any of these files from anywhere shows within a second; turning voice off tells the voice daemon (`POST http://127.0.0.1:47321/stop`, with `?session=<id>` for one terminal) to stop talking at once. A pane running `claude attach` (a view onto a background session) only follows the global switch. When a dialog takes the input box's place (a permission prompt, a question, `/config`) the composer steps aside and your keys go to the dialog. If Cadre can't find Claude's input box at all (a Claude Code release that draws it differently), the box docks under the terminal instead, which gives up those rows (in the grid every Claude tile then keeps a one-line strip just under the terminal, with the tile's id at its right end where the text wraps; the focused tile's strip is the live box, the others are placeholders you click to move there). In the box you click to place the cursor, drag to select and type over it, double-click a word, ⌘Z undo, spellcheck and dictation, and long pastes or dictated text stay fully visible and editable (instead of collapsing into `[Pasted text #1 +40 lines]`). Enter sends the whole text to Claude in one go, Shift+Enter (or ⌥Enter) adds a line, and a docked box grows with the text up to 40% of its tile. Claude's own keys still reach it: Esc, Ctrl chords, Tab/Shift+Tab, PgUp/PgDn, and, while the box is empty, Enter and the arrows (menus, Claude's list of background agents and shells under its input; ⇧Arrow still switches panes), except ↑, which works like a shell's history: ↑ in an empty box brings back your last prompt to that pane's Claude, long pastes in full (read from Claude's own history, `~/.claude/history.jsonl`: that conversation's prompts first, then others sent in the same folder), ↑ again an older one, ↓ a newer one and then the empty box; once you edit a recalled prompt the arrows move the cursor again. With nothing on record (a pane where Cadre never heard Claude's session id), ↑ goes to Claude, which recalls into its own input, and the composer steps aside. When Claude asks for permission and the box is empty, the keyboard goes straight to Claude until it's answered (also when you switch to that pane after the prompt appeared). If Claude isn't actually running in the pane when you press Enter (say it crashed and left its title up), Cadre keeps your text in the box instead of sending it to the shell. The keyboard stays in the box when you click the terminal (the toggle is the way to Claude's own input); only a docked box hands it over on a click, turning light red while your keys go straight to Claude's own prompt, until you click the box again. ⌘C copies a selection dragged in the terminal whenever nothing is selected in the box. Each terminal keeps its own unsent draft while you switch panes and across Cadre quits and reloads (it's stored on the terminal's tmux session, so it goes away with the terminal, and like Claude's own prompt it doesn't survive a reboot). Screenshots on the clipboard still paste into Claude with ⌘V: Claude's `[Image #1]` shows at the front of the prompt line and the box carries on right of it with your draft still in it (Backspace in an empty box takes the last image off), holding still while Claude's status lines fold into `Pasting…` and back. macOS (Apple silicon) only
- **Quick entry** (double-tap ⌥) — tap Option twice in any app and a small prompt box appears near the bottom of the screen your pointer is on, over whatever you are working in; Cadre itself stays where it is. Under the text, a menu says which agent it goes to. It starts on the agent your last quick entry went to, or else on the one named `brobro-random`; click it, or press Tab, to pick any other named agent in any window (hidden or not), listed under their folders as in the hidden-terminals switcher, or **New agent**. A new agent is Claude started in a terminal of its own, kept out of the grid, in the folder set by `[quick_entry] directory`; the field beside the menu holds its name, `brobro-random`, or `brobro-random-2`, `-3`, … while that is taken, and you can write another (Return or Tab goes back to the text; a name already in use gets a number, and anything but letters, digits, `.`, `_` and `-` becomes a `-`). A new agent's first text is sent as `/brobro random <your text>`, for the `brobro` skill in that folder (`random` is the skill's mode for quick questions); texts after it, and every text to an agent already running, go in as they are. With no agent to start on, the box comes up on a new `brobro-random` and its Claude starts at once, so it boots while you write. Write (or dictate, or paste) what you want and press Enter. Sent from Chrome with Cadre Dispatch installed, Cadre stays behind and Dispatch's side panel on that tab shows the agent (opened with Control+Shift+D for you when the tab has none). Otherwise Cadre comes forward on that terminal in a window of its own (closing it leaves your grid window as it was; at the window limit it opens in full view in the grid instead), with the keyboard already in its input box for your next message, and your text is sent to its Claude, at once if it is up, or the moment its input box appears if you were faster. An agent that is already on show in a grid stays where it is and opens in full view. Shift+Enter adds a line, the box grows upward with the text, and you can drag it elsewhere. Esc closes the box, and the terminal of a Claude started for it (never an agent that was already running), and leaves you in the app you were in, even after you've clicked away from the box into another app or a Cadre window. Off until the folder is set (see [`docs/configuration.md`](docs/configuration.md)); macOS (Apple silicon) only. If Claude Desktop is running, turn off its own double-tap-Option quick entry, or both will answer
- **Status highlights** — agents glow when awaiting approval or done, so you never miss a prompt
- **Agent session persistence** — when you quit Cadre, any running Claude, Codex, or Gemini agents are gracefully terminated and their session IDs saved; on next launch the agents resume automatically where they left off
- **Live session persistence (experimental)** — when `tmux` is installed, each shell runs inside a detached tmux session by default, so agents *survive* an Cadre restart and reattach with full in-memory context instead of being resumed from a transcript. See [Configuration](docs/configuration.md#persistent-agent-sessions) and ADR-015 for details and current limitations.
- **Dynamic grid** — starts with a single terminal in full view; press ⌘N to add a terminal after the current one, and closing terminals compacts the grid forward
- **Grid view** — keep all agents visible simultaneously; single-click a pane to move focus to it (no shell is spawned; if the program in it uses the mouse, like Claude Code or vim, the click reaches it too, so you can click Claude's messages and buttons without expanding the tile), double-click to expand it to full screen; double-click a focused pane to return to the grid (works even over mouse-tracking programs like Claude/vim)
- **Name bars** — a bar on top of each terminal says which repo it is in, the branch or worktree when it isn't on main, and the agent's name (shortened from the branch on when there is little room); Claude Code's own copy of the name, on the line above its input, is drawn over. Terminals of the same repo have bars of the same colour, subfolders and worktrees included; a repo with one terminal showing has a grey bar. The focused terminal's bar is solid, and the others' text is dimmed. A box at the bar's right end tells its state by colour: green for done, amber (pulsing, with the terminal tinted) for needs you. While another app is in front, the text fades and a yellow line goes round the window
- **Resize grid tiles** — drag a line between tiles to resize them: a column line runs the grid's full height and a row line its full width, and the terminals on both sides reflow as you drag. The pointer turns into a resize arrow over a line; double-click a line, or click the ⊞ pill in the top-right strip (between the ☰ menu and the voice pill, shown as soon as you hover the corner), to split that grid back evenly. No tile can be dragged smaller than a few columns and rows. Each grid shape (3x2, 3x3, …) remembers its own lines per window, across restarts; a shape you reach for the first time keeps the column lines of the one you came from when it has as many columns (rows likewise)
- **Drag to reorder** — press and hold a grid tile (~¼s without moving), then drag: as soon as the cursor crosses into another tile, tiles slide springboard-style to make room (only the tiles between the old and new slot shift). Release to drop, Esc to snap the tile back to where it started. The arrangement survives closing terminals and app restarts; a revealed hidden terminal joins at the end of the grid rather than disturbing your arrangement. Moving the pointer right away instead selects text as usual, and Cmd+Click still opens links Keep dragging past the window edge: release on empty screen to open that terminal in a new window at the drop point, or release over another Cadre window to move it there, landing on the slot under the pointer (the target outlines the slot while you hover). A window emptied by a drag closes itself. A window's only terminal (shown full-size) can be dragged out the same way: hold still briefly, then drag.
- **Find in terminal** (⌘F) — search the focused pane's scrollback and visible screen (case-insensitive substring); the current match is highlighted and the view scrolls to it. Enter/Shift+Enter (or ↑/↓) jump between matches, the counter shows position (e.g. `3/12`), and Esc clears the search and returns to the live prompt
- **Worktree picker** (⌘T) — quickly `cd` into git worktrees for parallel agent work on separate branches; new worktrees are created outside the repo tree (configurable via `[worktree]` in `config.toml`) with automatic post-create initialization
- **Recent folders** (⌘O) — quickly `cd` into recently visited directories with instant search filtering (start typing to narrow the list), substring highlighting, arrow key navigation, and ⌘1–⌘9 quick selection
- **Hide terminals** (⌘J / ⌘⇧J) — pull a terminal out of the grid with ⌘J to declutter (it keeps running in the background); press ⌘⇧J to open a searchable switcher listing the hidden terminals grouped by repo (an orange heading with the folder's name, then each terminal there by its agent's name, or `shell` when no agent named it; the same grouping and order as Cadre Dispatch's agent picker) with live agent status (needs you / working / done / idle — driven by Claude's hooks: "needs you" only appears for real permission/input requests (not a session idling at the prompt), "working" only shows while Claude is actually processing, and "needs you" / "done" are sticky cues that clear back to idle once you view the terminal; "hosting" when the terminal is serving a local TCP port, and a plain dash when Claude never ran there), then filter by typing the folder or agent name, navigate with arrows or the mouse (a list too long for the window scrolls), and Enter/click to bring one back into the grid (hovering a row shows an × at its right edge; click it to close that terminal without revealing it, with the usual confirmation when a process is still running). A count pill in the top-right corner shows how many are hidden, and hidden terminals stay hidden across restarts
- **Diff review comments** — click diff lines in the ⌘D overlay to leave inline comments with multiline wrapping, then send them all to a running agent (or start one) with the "Send to agent" button
- **Story viewer** — run `cadre story <filename>` to open a scrollable overlay that renders PR story files with prose text and diff-colored code blocks
- **MCP session control** — run `cadre-mcp` from an MCP client to ask the running Cadre app to create a terminal session in a requested working directory (`spawn_session`) close one and reclaim its slot (`close_session`), show one in the grid (`reveal_session`), or list what is open and what each terminal is called (`list_sessions`, also `cadre state` from any Cadre terminal); `cadre snapshot` saves a window's frame as a PNG
- **Reader mode** (⌘R) — open a centered markdown reader for the selected terminal's history (works in full view and grid) with live updates, bottom pinning, incremental search (⌘F, Enter/Shift+Enter), markdown tables with inline cell styling (bold/italic/code/links/strikethrough), task checkboxes (emoji), clickable links, shared draggable scrollbar, and left-to-right gradient separators before command prompts (OSC 133 + fallback heuristics)

### Terminal Essentials
- Smooth animated transitions for grid expansion, contraction, and reflow (cells and borders move/resize together)
- Wakeable idle input handling keeps typing responsive after short idle periods instead of waiting on a fixed sleep window
- Keyboard navigation: ⌘+Return to expand, ⌘1–⌘0 to switch grid slots, ⇧Arrow to move focus in grid view (plays a brief wave animation on the destination terminal; ⌘←/→ instead jump to line start/end in the focused terminal), ⌘N to add, ⌘W to close a terminal (asks first when a command is running in it or its agent still has a background shell going; an agent on its own closes straight away; closes the window when it's the last terminal there and other windows are open, Chrome-style; restarts it when it's the only terminal in the only window), ⌘⇧T to reopen the last closed terminal (press again to go further back, up to 10; it reopens in the same folder and the same place in the grid (at the end if you have rearranged the grid since), and resumes its Claude conversation, or re-attaches when the pane was attached to a background session, but the shell's scrollback and any other running command are gone, since closing killed them; Codex/Gemini panes come back as a plain shell; closing a whole window isn't covered; the list is cleared when Cadre quits), ⌘⇧N to open a new window (its first terminal starts in the focused terminal's directory; each window has its own grid), ⌘⇧P to move the focused terminal out into its own new window (the agent, shell and tmux session carry over untouched; a window's last visible terminal stays put), ⌘⇧W or the close button to close a window (confirms if something is still running there, discards its terminals; the last window quits instead), ⌘J to hide a terminal from the grid (⌘⇧J opens the searchable hidden-terminals picker), ⌘T for worktrees, ⌘O for recent folders, ⌘D for repo-wide git diff (staged + unstaged + untracked), ⌘R for reader mode, ⌘F to find in the focused terminal, ⌘⇧↓ to jump the focused terminal to the bottom of its scroll (sends Ctrl+End — useful in Claude Code, where it's normally Ctrl+End but macOS window managers grab the physical Ctrl+Fn+→), ⌘/ for shortcuts (the top-right pills stay tucked away behind a tiny app-icon tray in the corner, so they don't cover the terminal: hovering the tray slides in the voice pill (when voice readout is installed), a ⊞ pill that puts the grid's lines back to even spacing (while the grid has more than one tile) and a ☰ menu pill, and hovering the menu slides the help/recent-folders/worktree/hidden-count pills out from under it; everything slides away once the pointer leaves, and stays out while one of them is open); in kitty-protocol apps (e.g. Claude Code) modified Tab/Enter/Backspace are sent as real key events, so ⌥Enter inserts a newline and ⌥Delete deletes a word per the app's own bindings; quit with ⌘Q or the window close button (if terminals are still running, a 4-second **Undo Close** window lets you cancel before it quits)
- Git diff overlay title shows the repo root folder being diffed
- Terminal dimensions track grid/full mode so content wraps inside the visible area
- Scrollback with trackpad/wheel support and an auto-hiding draggable scrollbar in terminal views
- OSC 8 hyperlink support (Cmd+hover to underline, Cmd+Click to open); works in both full view and grid view, including detected URLs and existing file paths. Relative OSC 8 targets (e.g. `docs/FOO.md`, as emitted by Claude Code for local files) are resolved against the pane's working directory. Shells get `FORCE_HYPERLINK=1` so CLIs that feature-detect hyperlink support (Claude Code and friends) emit real OSC 8 links instead of plain colored text (export `FORCE_HYPERLINK=0` to opt out)
- Text selection & clipboard: drag to select (double-click a word, triple-click a line), ⌘C to copy, ⌘V to paste, and right-click for a context menu (Paste plus every window and terminal shortcut; in grid view it acts on the pane you clicked; outside the main window, the one with the most terminals, it also offers Move to Main Window, and a window's only terminal isn't offered Move to Separate Window). Inside programs that capture the mouse (Claude, vim, pagers), hold ⇧ while dragging to select locally instead of forwarding the mouse to the program
- Replies to OSC 4/10/11 color queries using the live terminal palette/default colors so Codex and similar CLIs do not stall on startup probes
- Kitty keyboard protocol for enhanced key handling
- Persistent window state and font size across sessions; every open window and which terminals it held is restored on relaunch
- The native macOS title bar is tinted to the theme background, with the app name at its far right (title text and traffic lights follow the theme's light/dark luminance)
- UI chrome (menus, overlays, pills, dialogs, scrollbar) is derived from the theme background in both modes: lighter surfaces on dark themes, darker on light ones, so custom themes stay cohesive

## Installation

### Download Pre-built Binary (macOS)

Download the latest release from the [releases page](https://github.com/forketyfork/architect/releases).

**For Apple Silicon (M1/M2/M3/M4):**
```bash
curl -LO https://github.com/forketyfork/architect/releases/latest/download/cadre-macos-arm64.tar.gz
tar -xzf cadre-macos-arm64.tar.gz
xattr -dr com.apple.quarantine Cadre.app
open Cadre.app
```

**For Intel Macs:**
```bash
curl -LO https://github.com/forketyfork/architect/releases/latest/download/cadre-macos-x86_64.tar.gz
tar -xzf cadre-macos-x86_64.tar.gz
xattr -dr com.apple.quarantine Cadre.app
open Cadre.app
```

**Note**:

* These GitHub release archives are ad-hoc signed so macOS can launch them locally, but they are not Developer ID signed or notarized.
* Clear the quarantine attribute before first launch, or macOS may block the app.
* The archive contains `Cadre.app`. You can launch it with `open Cadre.app` or run `./Cadre.app/Contents/MacOS/cadre` from the terminal. The MCP helper is bundled at `./Cadre.app/Contents/MacOS/cadre-mcp`. Keep the bundle contents intact.
* Not sure which architecture? Run `uname -m` - if it shows `arm64`, use the ARM64 version; if it shows `x86_64`, use the Intel version.

### Homebrew (macOS)

**Prerequisites**: Xcode Command Line Tools must be installed:
```bash
xcode-select --install
```

Install via Homebrew (builds from source):
```bash
# Tap the repository (note: requires full repo URL since the formula is in the main repo)
brew tap forketyfork/architect https://github.com/forketyfork/architect

# Install cadre
brew install cadre

# Copy the app to your Applications folder
cp -r $(brew --prefix)/Cellar/cadre/*/Cadre.app /Applications/

# MCP clients can use the helper on PATH
cadre-mcp
```

Or install directly without tapping:
```bash
brew install https://raw.githubusercontent.com/forketyfork/architect/main/Formula/cadre.rb
cp -r $(brew --prefix)/Cellar/cadre/*/Cadre.app /Applications/
```

### Build from Source

See [`docs/development.md`](docs/development.md) for the full development setup. Quick start:
```bash
nix develop
just build
```

Source builds install both executables under `zig-out/bin/`: `cadre` and `cadre-mcp`.

## Hooks

Cadre **auto-installs Claude Code's hooks on startup** (idempotent) — including the `SessionStart` hook that captures each agent's resume id live, so a conversation can be restored after a full machine reboot rather than coming back as a bare shell. You don't need to run anything for Claude.

To (re-)install hooks manually, or to add Codex/Gemini hooks, use the `cadre` command available in the terminal:
```bash
cadre hook claude
cadre hook codex
cadre hook gemini
```

## MCP

`cadre-mcp` is a stdio MCP server for local clients. It exposes four tools, `spawn_session`, `close_session`, `reveal_session` and `list_sessions`, which forward the request to the running Cadre app. It does not launch Cadre by itself.

`spawn_session` arguments:
```json
{
  "cwd": "/absolute/path/to/worktree",
  "command": "codex",
  "display_name": "Issue 291"
}
```

`cwd` is required. `command` and `display_name` are optional. `command` is typed into the new shell, unless `"run_at_start": true` is passed: then the shell runs it once its startup files have loaded, the way a restored terminal resumes its agent, so nothing shows as typed and nothing the terminal answers the shell meanwhile can mix into it (zsh only; 511 bytes at most). On success, the tool returns structured content with `status`, `session_id`, and `slot_index`. If Cadre is not running, the grid is full, `cwd` is invalid, or spawning fails, the tool returns an MCP tool error with a stable `code` and `message`.

`close_session` is the inverse: it closes a terminal session and reclaims its grid slot (the same path as the close-pane keybinding, so the pane is removed rather than left dead). Pass exactly one identifier — the `session_id` returned by `spawn_session`, or a `slot_index`:
```json
{ "session_id": 12 }
```
On success it returns structured content with `status: "closed"` and the `session_id`. An unknown identifier returns an MCP tool error with code `not_found`.

`reveal_session` takes the same identifier and shows that session in the grid, focused: a hidden session is unhidden (it lands at the end of the grid), and a zoomed pane drops back to the grid. It returns `status: "revealed"` and the `session_id`.

`list_sessions` takes no arguments and returns what Cadre has open, the same snapshot `cadre state` prints (see below), as structured content. Inside a Cadre terminal, `cadre state` prints it as JSON:
```json
{
  "voice": true,
  "windows": [{ "index": 0, "focused": true, "view": "Grid", "focused_session": 7, "composer_off": false,
                 "grid": "3x2", "col_lines": [0, 720, 1640, 2880], "row_lines": [0, 1000, 1800] }],
  "sessions": [
    { "id": 7, "name": "campaigner", "window": 0, "slot": 2, "hidden": false, "dead": false,
      "cwd": "/Users/me/repos/kimoyo", "tmux_session": "cadre-<epoch>-7", "claude_live": true,
      "agent": "claude", "agent_session_id": "ef9d307e-…", "voice": "on", "pty": "141x62" }
  ]
}
```
Each window's `col_lines`/`row_lines` are its grid lines in render pixels, the outer ones included, and each session's `pty` is its terminal size (columns x rows).
`sessions` lists every open terminal in grid order, window by window. `id` is the terminal's `CADRE_SESSION_ID`, the `session_id` the other tools take. `name` is the agent's name as Cadre lists it (the hidden-terminals switcher shows `shell` where it is `null`): from Claude's terminal title, or, when the title isn't Claude's (a `claude attach` view of a background session), from the rule over Claude's input box. `voice` is the global readout switch, and each session's `voice` is `on`, `silenced` or `muted`.

`cadre snapshot [window]` saves that window's next frame (default: the focused window) as a PNG and prints its path (`cadre-snapshot-<window>.png` beside the control socket, overwritten each time). Cadre reads back its own drawing, so there is no Screen Recording prompt, and it works for a hidden test instance too. It holds SDL's drawing only: the composer's native text view and the quick entry panel are not in it.

For release downloads, use:
```bash
./Cadre.app/Contents/MacOS/cadre-mcp
```

For Homebrew installs, `cadre-mcp` is also symlinked onto `PATH`; the app-bundle fallback is:
```bash
$(brew --prefix)/Cellar/cadre/$(brew list --versions cadre | awk '{print $2}')/Cadre.app/Contents/MacOS/cadre-mcp
```

## Configuration

Cadre stores configuration in `~/.config/cadre/`:

* `config.toml`: read-only user preferences (edit via `⌘,`).
* `persistence.toml`: runtime state (window position/size, font size, terminal cwds), managed automatically.

Common settings include font family, theme colors, grid font scale, and logging minimum severity (`[logging].min_level`). Set `[theme].mode = "light"` for a light theme matched to the Cacha companion app (background `#D6D6D5` + a readability-tuned light palette); see [`docs/configuration.md`](docs/configuration.md#light-mode). On macOS, structured app logs are written to `~/Library/Logs/Cadre/` with size-based rotation at 10 MiB, including startup/shutdown markers and grid/full view transition events at `INFO`. The grid size is dynamic and adapts to the number of terminals. Remove the files to reset to the default values.

## Troubleshooting

* **Upgrading from an install named Architect**: the app, binary, config dir (`~/.config/cadre`), log dir, tmux session prefix, sockets and `CADRE_*` env vars were all renamed from `architect`. Quit the app and run `scripts/migrate-to-cadre.sh` once: it moves config/logs and renames live tmux sessions so your terminals reattach. Hook commands in `~/.claude/settings.json` are rewritten on the next launch, and panes started before the rename keep notifying via `ARCHITECT_*` fallbacks until they restart.
* **"Operation not permitted" in ~/Documents inside a pane**: panes run under a small Cadre helper (`cadre host`) so they keep folder access after Cadre restarts (ADR-016). Panes that were already open before you upgraded to this version still depend on the Cadre instance that started them; restart them once (close and reopen, or `~/.claude/scripts/cadre-tmux-migrate.sh` for all at once; Claude conversations resume).
* **App won't open (Gatekeeper)**: run `xattr -dr com.apple.quarantine Cadre.app` after extracting the release.
* **Font not found**: ensure the font is installed and set `font.family` in `config.toml`. The app falls back to `SFNSMono` on macOS.
* **Missing symbol glyphs**: fallbacks try the bundled Symbols Nerd Font, then `Arial Unicode MS`, then `STIXTwoMath` (if available) before emoji.
* **Emoji alignment**: single-codepoint emoji are centered using glyph metrics; if they appear off, try a different primary font or font size.
* **Reset configuration**: delete `~/.config/cadre/config.toml` and `~/.config/cadre/persistence.toml`.
* **Crash after closing a terminal**: update to the latest build; older builds could crash after terminal close events on macOS.
* **Known limitations**: emoji fallback is macOS-only; keybindings are currently fixed.

## Documentation

* [`docs/ai-integration.md`](docs/ai-integration.md): set up Claude Code, Codex, and Gemini CLI hooks for status notifications, plus the `cadre-mcp` `spawn_session` interface.
* [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): architecture overview and system boundaries.
* [`docs/configuration.md`](docs/configuration.md): detailed configuration reference for `config.toml` and `persistence.toml`.
* [`docs/development.md`](docs/development.md): build, test, and release process.
* [`CLAUDE.md`](CLAUDE.md): agent guidelines for code assistants.

## Related Tools

Cadre is part of a suite of tools I'm building for AI-assisted development:

- [**Stepcat**](https://github.com/forketyfork/stepcat) — Multi-step agent orchestration with Claude Code and Codex
- [**Marx**](https://github.com/forketyfork/marx) — Run Claude, Codex, and Gemini in parallel for PR code review
- [**Claude Nein**](https://github.com/forketyfork/claude-nein) — macOS menu bar app to monitor Claude Code spending

## License

MIT
