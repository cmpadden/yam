<p align="center">
  <img src="assets/wicker-basket-yams-pixel.jpg" width="160" height="160" alt="Pixel-art wicker basket of yams">
</p>
<p align="center"><em>yam - yet another multiplexer</em></p>

# yam

`yam` is an experimental terminal multiplexer written in Zig. Its prototype goal is to compose PTY-backed panes using libghostty as the terminal-emulation engine, with mux-owned UI rendered above pane content.

The first vertical slice is intentionally small: a single client and two local shells in independently sized libghostty-backed PTY panes. yam owns the outer terminal's alternate screen, routes input to the focused pane, parses each application's output through libghostty, composes both panes, and propagates resizes. Pane labels are mux UI rendered after live pane content.

## Status

Early implementation. This is a real two-pane local multiplexer—not a tmux replacement yet. It currently has a fixed side-by-side split, basic focus/label modes, and no sessions, scrollback UI, copy mode, or mouse input. PTY output redraws only its own pane; focus and label changes redraw shared UI only. libghostty-derived cell colors and basic text styles are rendered; ANSI 16/256 palette colors remain palette-indexed so the outer terminal theme resolves them. A durable cell-diff/output-queue renderer is still pending.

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

Run `zig build run` from a real terminal (not a redirected/piped stdin), or use `./scripts/smoke.sh`. yam starts two interactive `$SHELL` instances.

### Current bindings

| Binding | Behavior |
| --- | --- |
| `Ctrl-a h` / `Ctrl-a l` | Focus the pane to the left / right. |
| `Ctrl-a j` / `Ctrl-a k` | Focus the pane below / above. The current side-by-side layout has no vertical neighbor, so these currently do nothing. |
| `Ctrl-a o` | Focus the other open pane. |
| `Ctrl-a q`, then `0` / `1` | Show pane labels for two seconds; press the unprefixed displayed number to focus that open pane. |
| `Ctrl-a 0` / `Ctrl-a 1` | Also focus that open pane directly. |
| `Ctrl-a x` | Close the active pane; the remaining pane expands to fill the window. |
| `Ctrl-a d` | Exit yam and restore the outer terminal. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

When a pane's child process exits naturally (for example, `exit` or `Ctrl-d` in its shell), yam also closes that pane immediately. The surviving pane expands to the complete terminal; when the last pane exits, yam restores the outer terminal and exits.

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
so the outer terminal theme resolves their final appearance. With the current
two-pane layout, the one shared separator is adjacent to the active pane and
uses `pane-active-border`. The initial parser accepts `ctrl-a` through `ctrl-z`
for `prefix`; unknown or malformed settings are ignored. A config file is
optional.

## Repository layout

- `src/` — implementation. `pty_loop.c` currently contains the POSIX PTY lifecycle and libghostty renderer; Zig owns executable startup and the build graph.
- `deps/ghostty/` — pinned upstream libghostty source submodule.
- `research/` — initial scope, architecture, decisions, and design notes.

## Design principle

Applications never render directly to the outer terminal. They write to a PTY; yam parses the PTY stream into per-pane terminal state, composes a complete frame, and renders mux UI last. This is the basis for durable pane labels and other mux-owned overlays.
