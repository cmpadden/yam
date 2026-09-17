<p align="center">
  <img src="assets/wicker-basket-yams-pixel.jpg" width="160" height="160" alt="Pixel-art wicker basket of yams">
</p>
<p align="center"><em>yam - yet another multiplexer</em></p>

# yam

`yam` is an experimental terminal multiplexer written in Zig. Its prototype goal is to compose PTY-backed panes using libghostty as the terminal-emulation engine, with mux-owned UI rendered above pane content.

Yam owns the outer terminal's alternate screen, routes input to the focused pane, parses each application's output through libghostty, composes pane state and mux-owned separators into a semantic frame, and propagates resizes.

## Status

Early implementation—not a tmux replacement yet. A session owns ordered, named windows; each window owns an unlimited binary split tree of PTY-backed panes. Every split divides the focused pane in half, and closing a pane promotes its sibling subtree into the released space. Background-window PTYs continue to drain into libghostty while only the active window is composed and rendered. ANSI 16/256 colors remain palette-indexed so the outer terminal theme resolves them. Scroll mode supports viewport movement through retained pane history; text selection/search, mouse input, and an fzf-style window picker remain pending.

The Ghostty source is a Git submodule pinned at `d4c88d8069912b653d707191388ca98e24751f12`. Clone recursively, or initialize it after cloning:

```sh
git submodule update --init --recursive
```

## Build

Requires Zig 0.16.0 or newer:

```sh
zig build
zig build run
```

Run `zig build run` from a real terminal (not redirected or piped). Yam starts one interactive `$SHELL` in a full-screen pane.

### Sessions and events

Yam runs each session in an independent daemon. `Ctrl-a d` detaches the
terminal client while panes continue running; a later invocation can attach to
the retained session.

```sh
# Create and attach a generated-name session, or give it a human-readable name.
yam session create
yam session create work

# Show: name, generated durable ID, window count, and attachment state.
yam sessions list

# Attach or delete by a unique human-readable name, or by the generated ID.
yam session attach work
yam session delete work

# Replay the retained canonical event journal.
yam events <name-or-id>
yam events --since 42 <name-or-id>
```

Bare `yam` creates a session when none exist and attaches the only live
session automatically. When more than one live session exists, use `yam
sessions list` and `yam session attach <name-or-id>`; the interactive chooser
is still in progress. Session names must be nonempty, at most 63 bytes, and
must not contain tabs or newlines. Names need not be unique; use the generated
ID shown by `yam sessions list` to disambiguate duplicates.

Events are retained under `~/.yam/sessions/<generated-id>/events.log`. They
record Yam operations and compact non-sensitive details (such as resize
geometry and accepted input byte counts), never raw terminal input or PTY
output. `yam events --follow` is planned but not implemented yet.

When invoking through Zig, put Yam arguments after `--`:

```sh
zig build run -- sessions list
zig build run -- session create work
```

### Current bindings

| Binding | Behavior |
| --- | --- |
| `Ctrl-a c` | Create and select a new one-pane window. |
| `Ctrl-a n` / `Ctrl-a p` | Select the next / previous open window. |
| `Ctrl-a ,`, then type a name and Return | Rename the active window. |
| `Ctrl-a w` | Open the current-session window picker. |
| Picker: text / Backspace | Filter named windows. |
| Picker: `Ctrl-n` / `Ctrl-p` | Move selection. |
| Picker: Return / Escape / `q` | Select / cancel. |
| `Ctrl-a v` | Split the focused pane top/bottom (`tmux split-window -v`). |
| `Ctrl-a s` | Split the focused pane left/right (`tmux split-window -h`). |
| `Ctrl-a h` / `Ctrl-a l` | Focus the nearest pane to the left / right. |
| `Ctrl-a j` / `Ctrl-a k` | Focus the nearest pane below / above. |
| `Ctrl-a o` | Focus the next pane. |
| `Ctrl-a x` | Close the active pane and collapse its split. |
| `Ctrl-a [` | Enter scroll mode for the focused pane. |
| Scroll mode: `Ctrl-u` / `Ctrl-d` | Scroll up / down half a pane. |
| Scroll mode: `k` / `j` | Scroll up / down one row. |
| Scroll mode: `q`, Escape, or Return | Return to the live pane viewport. |
| `Ctrl-a d` | Exit yam and restore the outer terminal. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

Each pane retains up to 10,000 physical lines of scrollback. Pane output continues to be drained while scroll mode is active; leaving the mode returns to the live bottom viewport. Search and text selection are not implemented yet.

When a pane's child process exits naturally (for example, `exit` or `Ctrl-d` in its shell), yam also closes that pane immediately. The surviving pane expands to the complete terminal. When every pane in a window has exited, Yam closes that window and selects the next open window; when the last window closes, Yam restores the outer terminal and exits.

### Configuration

yam reads `$XDG_CONFIG_HOME/yam/config`, falling back to
`~/.config/yam/config`. Its syntax intentionally follows Ghostty's simple
`key = value` convention. Blank lines and `#` comments are ignored.

```ini
# Defaults: ctrl-a and colour238 for both border styles.
prefix = ctrl-a
pane-border = colour238
pane-active-border = colour238
```

`pane-border` and `pane-active-border` accept tmux-style `colour0` through
`colour255` (or `color0` through `color255`) and are emitted as indexed colors,
so the outer terminal theme resolves their final appearance. Split separators
currently use `pane-active-border`; differentiated inactive separators will use
`pane-border`. The parser accepts `ctrl-a` through `ctrl-z`
for `prefix`; unknown or malformed settings are ignored. A config file is
optional.

## Repository layout

- `src/` — Zig session/window/pane ownership, split layout, semantic compositor, ANSI diff renderer, and a narrow C PTY/libghostty bridge.
- `deps/ghostty/` — pinned upstream libghostty source submodule.
- `research/` — initial scope, architecture, decisions, and design notes.

## Design principle

Applications never render directly to the outer terminal. They write to a PTY; yam parses the PTY stream into per-pane terminal state, composes a complete frame, and renders mux UI last. This is the basis for durable pane labels and other mux-owned overlays.
