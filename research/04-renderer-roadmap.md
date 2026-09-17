# Renderer completion roadmap

## Definition of done

yam's rendering path is complete enough for serious interactive use when a
pane update does not repaint unrelated presentation state, never loses a
partial output batch, preserves terminal semantics, and exposes a measured
performance envelope.

```text
PTY bytes
  → libghostty pane terminal state
  → semantic pane snapshot (no ANSI emission)
  → yam desired composed frame
  → changed styled spans vs presented frame
  → bounded/coalescing byte queue
  → capability-aware ANSI backend
  → outer terminal
```

`presented_frame` advances only after its corresponding bytes have been fully
written. A failed/short write must never cause yam to believe the display is
newer than it is.

## Required implementation work

### R1 — verify terminal extraction

- [x] Pin libghostty and use its public render-state API.
- [x] Define a C-compatible semantic cell snapshot boundary.
- [ ] Test extraction against text, styled blanks, palette/RGB colors, wide
  characters, and combining graphemes.
- [x] Preserve whole UTF-8 grapheme clusters in owned row-local memory.

### R2 — compose a desired outer frame

- [x] Define an owned Zig `Frame`, semantic `Color`, `Style`, default blank,
  and wide-tail model.
- [x] Define clipped pane-to-outer-frame blitting and changed spans.
- [x] Give every live pane a snapshot/frame and map only dirty libghostty rows
  into an outer `desired_frame`.
- [x] Compose separators and overlays into that same frame, with cursor state
  serialized after cell presentation.
- [x] Invalidate overlay rows when overlays appear/disappear.

### R3 — serialize a diff, not terminal state

- [x] Turn changed cells into style-compatible spans on damaged rows.
- [x] Retain SGR state across changed spans and avoid redundant default resets.
- [x] Preserve default, ANSI 16, indexed 256, and RGB colors without early
  palette resolution.
- [x] Correctly serialize styled blank cells and reset stale attributes.
- [x] Treat a wide glyph plus its tail as one atomic output unit.
- [x] Serialize complete UTF-8 grapheme clusters.
- [x] Place/show/hide the physical cursor after all cells and overlays.

### R4 — reliable outer-terminal I/O

- [x] Make stdout nonblocking.
- [x] Maintain a bounded byte queue with explicit partial-write offsets.
- [x] Poll stdin, pane PTYs, and outer stdout writability in one event loop.
- [x] Coalesce an obsolete pending diff into the newest desired frame.
- [x] Keep only one queued presentation transaction and detach on failed
  delivery, forcing a full redraw for the next attachment.
- [ ] Use synchronized updates when available, with a conservative fallback.

### R5 — capabilities and policy

- [ ] Model terminal capability profiles rather than assuming Ghostty.
- [ ] Detect/configure truecolor, 256 colors, synchronized output, cursor
  shape, styled underline, hyperlinks, paste, focus, and mouse support.
- [ ] Define deterministic color/style downgrade behavior.
- [ ] Advertise a deliberate `$TERM`/terminfo entry for pane programs.

### R6 — regressions and measurement

- [x] Unit-test frame composition, span segmentation, color serialization,
  styled blank replacement, wide cells, and overlay restoration.
- [ ] PTY integration tests: child exit, resize, focus, label selection, close.
- [ ] Record bytes written and render latency per event-loop turn.
- [ ] Benchmark idle, shell output, Pi streaming, `vim`, and `btop`.
- [ ] Use visual regression captures in a controlled terminal emulator where
  practical.

## Current state

The renderer now retains pane-local semantic frames, propagates libghostty
row damage through incremental outer-frame composition, stores graphemes in
replaceable row-local arenas, and scans only damaged rows during ANSI output.
A correctness-first full redraw remains available for attach, resize, and
layout changes. Remaining work is primarily terminal capability policy,
synchronized-update support, broader PTY/visual regressions, and end-to-end
latency instrumentation.
