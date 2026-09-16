# Initial architecture

## Objective

Build a local, single-client terminal multiplexer that runs programs in PTY-backed panes, preserves a terminal model for each pane, and composes the final terminal frame itself. A program such as Pi must not be able to erase mux-owned pane labels while it redraws.

## Non-goals for the first prototype

- tmux configuration, command language, control mode, plugins, or format strings;
- a detached server, socket protocol, attach/reattach, or remote clients;
- copy mode, scrollback UI, mouse support, images, clipboard integration, and terminal recording;
- optimized incremental rendering.

These are future layers, not prerequisites for proving composition.

## Component model

```text
                         outer terminal
       input ─────────────────┐       ▲ composed ANSI frame
                              ▼       │
                     ┌───────────────────────┐
                     │ zmux client/runtime   │
                     │ raw-mode terminal I/O │
                     │ input dispatcher      │
                     │ layout + compositor   │
                     │ mux UI (top layer)    │
                     └───────┬───────────────┘
                             │ pane frame requests
              ┌──────────────┼──────────────┐
              ▼              ▼              ▼
       ┌────────────┐ ┌────────────┐ ┌────────────┐
       │ Pane       │ │ Pane       │ │ Pane       │
       │ PTY + child│ │ PTY + child│ │ PTY + child│
       │ libghostty │ │ libghostty │ │ libghostty │
       │ terminal   │ │ terminal   │ │ terminal   │
       └─────┬──────┘ └─────┬──────┘ └─────┬──────┘
             │              │              │
           shell / Pi / vim / other interactive programs
```

Each pane owns exactly one child process, PTY master, and terminal-emulator instance. The runtime owns the outer terminal, all layout state, focus, rendering, and mux UI.

## Terminal state versus composed frame

libghostty stays authoritative for **each pane's terminal semantics**. zmux's composed frame is not a second terminal emulator; it is the terminal-sized presentation state for one attached outer-terminal client.

```text
                    ┌──────────────────────────────┐
                    │ outer terminal / Ghostty app │
                    └──────────────▲───────────────┘
                                   │ ANSI diff output
                    ┌──────────────┴───────────────┐
                    │ zmux composed Frame           │
                    │                               │
                    │ pane 0 cells │ separator │    │
                    │ pane 1 cells │ labels    │    │
                    │ cursor       │ status UI │    │
                    └──────▲──────────────────▲─────┘
                           │                  │
             copied/composed cells      zmux-owned UI cells
                           │
          ┌────────────────┴─────────────────┐
          │                                  │
┌─────────▼─────────┐              ┌─────────▼─────────┐
│ libghostty pane 0 │              │ libghostty pane 1 │
│ terminal state    │              │ terminal state    │
│                   │              │                   │
│ primary/alternate │              │ primary/alternate │
│ screen, cursor,   │              │ screen, cursor,   │
│ styles, modes,    │              │ styles, modes,    │
│ scrollback, etc.  │              │ scrollback, etc.  │
└─────────▲─────────┘              └─────────▲─────────┘
          │                                  │
       PTY 0                              PTY 1
          │                                  │
     Pi / shell / vim                   shell / htop
```

**libghostty owns:** VT parsing, primary/alternate screens, cursor and modes, scrollback, graphemes, wide-cell semantics, styles, and terminal replies to the pane PTY.

**zmux owns:** mapping pane-local cells into outer coordinates, separators and overlays, the physical cursor, capability-aware ANSI serialization, the previously presented frame, and coalescing outer-terminal output.

A PTY update changes libghostty pane state. zmux copies only the corresponding dirty pane rows into its `next_frame`, reapplies any overlapping UI, diffs `next_frame` against `presented_frame`, queues the resulting ANSI spans, and updates `presented_frame` only when those spans are written.

## Event flow

### Application output

1. An event loop reads nonblocking bytes from a pane PTY master.
2. `vt/ghostty` feeds the bytes to that pane's libghostty terminal.
3. libghostty updates terminal state and may issue effects, including a request to write a terminal reply.
4. zmux writes any reply to **that same pane's** PTY master.
5. zmux marks the pane/frame dirty and schedules a render.
6. The compositor reads cells from every visible pane, clips them to layout rectangles, then renders borders and UI.
7. The ANSI backend writes the composed outer frame to the physical terminal.

### Keyboard input

1. zmux reads bytes from the outer terminal in raw mode.
2. The input dispatcher recognizes mux bindings (default `Ctrl-a`, configurable through `~/.config/zmux/config`) or routes bytes to the focused pane's PTY.
3. A pane receives input only through its own PTY master.

### Resize

1. `SIGWINCH` marks terminal geometry stale; geometry is read outside the signal handler.
2. Layout computes every pane's new interior dimensions.
3. zmux updates each PTY with `TIOCSWINSZ` and resizes the corresponding terminal-emulator state.
4. zmux invalidates the complete outer frame and redraws.

## Rendering and overlay invariant

The outer terminal is written by **one renderer only**: zmux. Pane applications write to PTYs, never to the outer terminal.

A render pass has fixed layer order:

1. background and pane terminal cells;
2. shared pane separators (not per-pane outer boxes) and titles when implemented;
3. transient mux UI, including pane-number labels;
4. cursor visibility/position for the focused pane.

While pane-selection mode is active, every render reapplies labels after pane content. An app's frequent repaint therefore causes a later zmux frame with labels intact rather than erasing them.

Initial implementation may create and emit a full frame after every relevant event. A later diff backend compares the previous and next composed frame and emits only changed cells.

## Module boundary proposal

```text
src/
  main.zig             process startup and shutdown
  runtime.zig          event loop and orchestration
  terminal.zig         outer-terminal raw mode, alternate screen, ANSI backend
  input.zig            byte decoding, prefix state, commands
  pty.zig              PTY creation, child lifecycle, nonblocking I/O, resize
  pane.zig             pane ownership and terminal-facing interface
  layout.zig           pane tree and rectangle calculation
  frame.zig            mux-owned cell/frame representation and composition
  ui.zig               borders, titles, labels, transient mode state
  vt/
    ghostty.zig        the only libghostty-specific adapter
```

`pane.zig` should depend on a small terminal interface exposed by `vt/ghostty.zig`, rather than on libghostty declarations directly. This limits churn from libghostty API changes and makes fixture-driven renderer tests possible without PTYs.
