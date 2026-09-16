# Renderer completion roadmap

## Definition of done

zmux's rendering path is complete enough for serious interactive use when a
pane update does not repaint unrelated presentation state, never loses a
partial output batch, preserves terminal semantics, and exposes a measured
performance envelope.

```text
PTY bytes
  → libghostty pane terminal state
  → semantic pane snapshot (no ANSI emission)
  → zmux desired composed frame
  → changed styled spans vs presented frame
  → bounded/coalescing byte queue
  → capability-aware ANSI backend
  → outer terminal
```

`presented_frame` advances only after its corresponding bytes have been fully
written. A failed/short write must never cause zmux to believe the display is
newer than it is.

## Required implementation work

### R1 — verify terminal extraction

- [x] Pin libghostty and use its public render-state API.
- [x] Define a C-compatible semantic cell snapshot boundary.
- [ ] Test extraction against text, styled blanks, palette/RGB colors, wide
  characters, and combining graphemes.
- [ ] Preserve whole UTF-8 grapheme clusters in owned memory; the current
  bridge intentionally records only the base codepoint.

### R2 — compose a desired outer frame

- [x] Define an owned Zig `Frame`, semantic `Color`, `Style`, default blank,
  and wide-tail model.
- [x] Define clipped pane-to-outer-frame blitting and changed spans.
- [ ] Give every live pane a snapshot/frame and map only dirty libghostty rows
  into an outer `desired_frame`.
- [ ] Compose separators, labels, exit status, and cursor into that same frame.
- [ ] Invalidate exact UI rectangles when overlays appear/disappear.

### R3 — serialize a diff, not terminal state

- [ ] Turn changed cells into style-compatible spans.
- [ ] Emit only necessary cursor movement and SGR transitions.
- [ ] Preserve default, ANSI 16, indexed 256, and RGB colors without early
  palette resolution.
- [ ] Correctly serialize styled blank cells and reset stale attributes.
- [ ] Treat a wide glyph plus its tail as one atomic output unit.
- [ ] Serialize complete UTF-8 grapheme clusters.
- [ ] Place/show/hide the physical cursor after all cells and overlays.

### R4 — reliable outer-terminal I/O

- [ ] Make stdout nonblocking.
- [ ] Maintain a bounded byte queue with explicit partial-write offsets.
- [ ] Poll stdin, pane PTYs, and outer stdout writability in one event loop.
- [ ] Coalesce an obsolete pending diff into the newest desired frame.
- [ ] Keep `presented_frame` synchronized with only fully emitted spans.
- [ ] Use synchronized updates when available, with a conservative fallback.

### R5 — capabilities and policy

- [ ] Model terminal capability profiles rather than assuming Ghostty.
- [ ] Detect/configure truecolor, 256 colors, synchronized output, cursor
  shape, styled underline, hyperlinks, paste, focus, and mouse support.
- [ ] Define deterministic color/style downgrade behavior.
- [ ] Advertise a deliberate `$TERM`/terminfo entry for pane programs.

### R6 — regressions and measurement

- [ ] Unit-test frame composition, span segmentation, color serialization,
  styled blank replacement, wide cells, and overlay restoration.
- [ ] PTY integration tests: child exit, resize, focus, label selection, close.
- [ ] Record bytes written and render latency per event-loop turn.
- [ ] Benchmark idle, shell output, Pi streaming, `vim`, and `btop`.
- [ ] Use visual regression captures in a controlled terminal emulator where
  practical.

## Current state

The prototype has libghostty per pane, semantic indexed color emission, dirty
row repainting, synchronized-update sequences, and child lifecycle handling.
It still directly emits ANSI while walking libghostty render state. That means
R2–R4 remain the essential architectural replacement, not optional polish.
