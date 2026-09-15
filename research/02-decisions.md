# Initial decisions and open questions

## Decisions

### D-001: New implementation, tmux-inspired UX

**Decision:** Start as a new Zig implementation with tmux-like vocabulary and a small familiar binding set. Do not modify tmux source for the prototype.

**Why:** tmux's grid, rendering, command, server/client, and compatibility behavior are mature but closely coupled. Replacing its emulator would be a broad internal rewrite before zmux could demonstrate its differentiating rendering model.

**Consequence:** The prototype is not compatible with existing `.tmux.conf` files or tmux automation. Compatibility is a later product decision.

### D-002: Zig 0.16 baseline

**Decision:** Use Zig 0.16.0, recorded in `build.zig.zon`.

**Why:** It is installed in the initial development environment and aligns naturally with Ghostty's implementation ecosystem.

**Consequence:** Upgrade only deliberately, including build and dependency validation.

### D-003: libghostty pinned behind a local adapter

**Decision:** Pin Ghostty at `d4c88d8069912b653d707191388ca98e24751f12` as the `deps/ghostty` Git submodule. The first integration is currently a narrow C bridge (`src/pty_loop.c`); move its libghostty surface into `src/vt/ghostty.zig` once the one-pane loop is decomposed.

**Why:** libghostty-vt is designed to be embeddable, but its C API is documented as unstable. This revision supplies the static `ghostty-vt-static` artifact and public headers used by zmux.

**Consequence:** No libghostty types, callbacks, or allocation rules outside the eventual adapter. The adapter owns creation, feeding PTY bytes, resizing, extracting visible cells, and receiving terminal-generated effects.

### D-004: One process is enough initially

**Decision:** The prototype has a single process that owns outer-terminal I/O and all pane PTYs.

**Why:** It makes rendering and cleanup straightforward and proves the core value without a socket protocol.

**Consequence:** Closing the outer terminal ends zmux and its children. Detached sessions are deferred.

### D-005: Full-frame renderer first

**Decision:** Compose and emit a complete frame for correctness before building a diff renderer.

**Why:** Layers, clipping, wide characters, cursor state, and resize correctness are easier to reason about with a single authoritative frame.

**Consequence:** The current implementation drains ready PTYs before one synchronized render batch, repaints only libghostty-reported dirty rows of changed panes, and redraws shared UI once. It does not clear the outer terminal during normal PTY output. A durable `previous_frame` cell diff and output queue remain necessary for optimal performance and back-pressure handling.

### D-006: Pane labels are compositor state

**Decision:** Pane selection labels are a timer-driven UI state, rendered on every frame while active.

**Why:** This directly tests the motivating problem: labels must survive a pane application's continuous redraw.

**Consequence:** Labels may flicker only if the outer terminal itself cannot keep up; application output cannot logically remove them.

### D-007: POSIX/macOS development target first

**Decision:** Develop against macOS/POSIX PTYs first; maintain a portable Unix-shaped boundary where inexpensive.

**Why:** PTY, signal, raw-mode, and process semantics are foundational and platform-specific. The initial environment is macOS.

**Consequence:** Linux/BSD support is a validation target after the prototype; Windows is out of scope.

## Assumptions to validate early

- The pinned libghostty build exposes enough stable-in-practice functionality to create a terminal, feed bytes, resize it, inspect visible cells, and handle terminal-write effects.
- Its licensing is compatible with zmux's eventual intended distribution. Do not select a zmux license until this is reviewed.
- The adapter can express wide/continuation cells and combining marks without losing rendering information.
- It is safe to call its API in the event-loop ownership model selected for zmux.
- The outer terminal supports the ANSI feature subset used by the initial renderer. Start with conservative cursor movement, SGR, erase, alternate-screen, and cursor visibility sequences.

## Open questions

1. **Dependency acquisition:** Build libghostty from a Git submodule, a pinned package/dependency, or a system installation? The answer should prioritize reproducible builds and reviewable revision pinning.
2. **Rendering access:** What exact libghostty API should expose visible row/cell data, colors, attributes, hyperlinks, and cursor information? Resolve against the pinned revision before defining `frame.Cell`.
3. **Terminal capabilities:** Should the prototype use terminfo from day one, or initially target modern xterm-compatible terminals and add capability negotiation later?
4. **Outer output queue:** The renderer now uses blocking writes to preserve frame correctness. Replace direct writes with a bounded, coalescing frame queue plus writable-FD polling before treating redraw-heavy TUIs as reliably responsive; never clear a frame and silently drop its replacement.
5. **Event loop:** Use Zig's polling primitives directly or adopt a small event library? Decide after the one-pane PTY experiment identifies integration needs.
6. **License:** What license should zmux use, and does it affect the acceptable Ghostty integration method?
7. **Name availability:** Verify `zmux` naming, binary, repository, package, and trademark conflicts before publishing.
8. **Outer-terminal protocol:** Which sequences (bracketed paste, focus reporting, mouse, synchronized updates) should zmux claim and forward in the first usable version?

## Explicit non-decisions

- Whether zmux will ever read `.tmux.conf`.
- Whether it will provide a tmux-compatible command/control protocol.
- Whether sessions use a daemon/client architecture in the long term.
- Whether it supports graphics protocols, sixel, Kitty graphics, or inline images.
