# Prototype design and milestones

## Definition of success

The first demonstrable zmux build runs two interactive programs in a split outer terminal. One can be Pi or another application that continuously redraws. Pressing `Ctrl-a q` displays numbered pane labels for a configured interval; those labels remain visible and selectable until expiry despite pane output.

This validates the product hypothesis and the key technical path: PTY → libghostty terminal state → zmux composition → outer terminal.

## MVP interaction contract

| Binding | Behavior |
| --- | --- |
| `Ctrl-a o` | Focus the next visible pane. |
| `Ctrl-a h` / `Ctrl-a j` / `Ctrl-a k` / `Ctrl-a l` | Move focus left / down / up / right when a pane exists in that direction. |
| `Ctrl-a q` | Enter pane-label mode for 2 seconds. |
| `0`–`9` in label mode | Focus the matching visible pane and leave label mode. |
| `Ctrl-a x` | Close the focused pane. |
| `Ctrl-a d` | Exit the prototype cleanly. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

All non-mux input goes verbatim to the focused pane. `prefix = ctrl-a` is the default and can be overridden in `~/.config/zmux/config`.

## Data model

### Geometry

```zig
const Rect = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
};
```

A layout tree calculates a terminal viewport for each pane plus mux-owned separator rectangles between adjacent panes. The physical terminal edges are not pane borders. Geometry cannot become zero-sized; if terminal size cannot accommodate the layout, hide or constrain panes deterministically rather than issuing invalid PTY sizes.

### Pane

A pane owns:

- stable ID and short visible label;
- child PID/process status;
- PTY master file descriptor;
- terminal adapter instance;
- viewport rectangle;
- dirty state.

The terminal adapter interface should conceptually include:

```zig
pub const Terminal = struct {
    pub fn feed(self: *Terminal, bytes: []const u8) !void;
    pub fn resize(self: *Terminal, columns: u16, rows: u16) !void;
    pub fn cell(self: *const Terminal, column: u16, row: u16) Cell;
    pub fn cursor(self: *const Terminal) Cursor;
    pub fn takeEffects(self: *Terminal, sink: *EffectSink) !void;
};
```

This is an architectural sketch, not a commitment to exact Zig signatures. `Cell`, `Cursor`, and effects must be designed around the selected libghostty revision.

### Frame

The renderer owns a terminal-sized `Frame` of normalized cells. A frame cell needs at least:

- grapheme/text representation;
- foreground and background color;
- style attributes such as bold, italic, underline, inverse, and dim;
- wide-character continuation semantics;
- an explicit blank/default representation.

It must not borrow memory from a libghostty row beyond the duration of composition unless that API guarantees lifetime. Copy or intern as appropriate.

### UI state

```zig
const PaneLabelMode = struct {
    expires_at_ns: i128,
    visible: bool,
};
```

The runtime checks expiry when polling events and before rendering. Labels are drawn in frame coordinates after all panes and shared separators. Their rectangle should overwrite enough cells to remain legible, with a selected/focused visual treatment.

## Milestone plan

### M0 — dependency spike

**Goal:** Establish a reproducible, pinned libghostty build and learn its actual API.

Deliverables:

- build wiring for a pinned upstream revision;
- `src/vt/ghostty.zig` that creates a fixed-size terminal, feeds a fixture, and reads enough state to inspect a row;
- a fixture test covering text, SGR colors, cursor movement, erase, and alternate screen;
- documented license/API observations in `research/02-decisions.md`.

Exit condition: `zig build test` proves that feeding a known VT byte stream produces expected visible cells.

### M1 — one-pane terminal loop

**Goal:** Run `$SHELL` in a PTY and display its libghostty-backed state in the outer terminal.

Deliverables:

- raw-mode guard with reliable restoration on normal exit and common termination paths;
- outer alternate screen and hidden cursor;
- PTY spawn, nonblocking reads/writes, child reaping, and `SIGWINCH` handling;
- PTY output feed and terminal-effect reply routing;
- full-frame ANSI output backend;
- outer resize updates both PTY and terminal adapter.

Exit condition: shell line editing and `vim` work through repeated resizes; exiting zmux restores the outer terminal state.

### M2 — fixed two-pane composition

**Goal:** Demonstrate independent terminal state and clipping.

Deliverables:

- two PTY-backed shells in a fixed vertical split;
- focus cycling and input routing;
- a shared separator between panes, without outer pane boxes;
- a full layout/frame redraw after output from either pane;
- resize behavior for both panes.

Exit condition: full-screen apps in either pane do not overwrite the other pane or shared separator.

### M3 — pane-label proof

**Goal:** Validate durable UI overlay behavior.

Deliverables:

- configurable `Ctrl-a` dispatcher and the MVP bindings;
- timer-driven pane-label mode;
- numeric pane selection;
- labels composited last on every render;
- manual test with Pi or another high-frequency TUI.

Exit condition: labels stay visible for their full timeout while the selected pane redraws continuously, and numeric focus selection works.

### M4 — dynamic splits and a first performance pass

**Goal:** Make the prototype useful enough for extended testing.

Deliverables:

- binary split layout tree;
- vertical/horizontal split commands;
- initial per-cell frame diffing or synchronized-update wrapping;
- basic error/status reporting.

Exit condition: three or more panes can be split and resized interactively without obvious corruption or unacceptable redraw artifacts.

## Failure and cleanup rules

- Install terminal cleanup before enabling raw mode or alternate screen.
- Do minimal work in signal handlers; record state and process it in the event loop.
- On controlled exit: leave alternate screen, show cursor, restore termios, close PTYs, terminate/reap remaining children.
- If a child exits, keep its pane visible with a simple exit status until it is replaced or closed; do not leave a stale PTY in the poll set.
- Treat malformed/unrecognized application terminal sequences as the emulator's concern; do not let an application stream write directly to the outer terminal.

## Manual acceptance matrix

Run after M3 and whenever rendering changes:

1. A normal shell: command output, colors, long lines, and resize.
2. `vim` or `nvim`: alternate screen, cursor, split/resize while active.
3. `htop`/`btop`: sustained redraw in one pane while the other is usable.
4. Pi: trigger active streaming/rendering, press `Ctrl-a q`, then a displayed pane number, and confirm labels persist through selection.
5. Unicode: wide characters, emoji, combining marks, and styled text beside shared separators.
6. Cleanup: `Ctrl-a d`, pane close with `Ctrl-a x`, child exit, and abnormal interruption all leave the outer terminal usable.

## Deferred performance model

The correct long-term renderer is a damage-aware compositor:

- panes report or are conservatively marked dirty after terminal-state changes;
- composition updates only dirty rectangles plus intersecting UI;
- a frame diff emits minimal cursor movement and SGR transitions;
- synchronized terminal updates are used when supported;
- a complete redraw remains available as a recovery/debug mode.

Correct layer ordering is non-negotiable; optimization must preserve it.
