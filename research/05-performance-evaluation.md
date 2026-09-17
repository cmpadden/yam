# Performance and architecture evaluation

## Executive summary

Yam's ownership model is sound: one durable server owns PTYs and terminal
state, one compositor owns the outer terminal, socket clients are replaceable,
and bounded output prevents a slow client from growing daemon memory without
limit. The unacceptable performance is not caused by the daemon/client split
itself. The initial unacceptable behavior came from doing fine-grained durable
work on input and discarding dirty-region information before presentation.

Two immediate hot-path problems were addressed with this evaluation:

1. Ordinary input is now forwarded as a contiguous run. Previously a 4 KiB
   paste caused roughly 4,096 PTY queue/flush operations, 4,096 clock samples,
   4,096 in-memory events, and—in a durable daemon—4,096 open/write/close
   journal transactions.
2. Each pane now retains its libghostty extraction scratch buffers. Previously
   every rendered pane allocated and freed a full cell array, grapheme buffer,
   and dirty-row array on every frame.

Those changes removed pathological constant factors. A subsequent renderer
pass now propagates row damage through composition and ANSI serialization,
uses row-local grapheme arenas, and retains a full-frame correctness fallback.
Persistent or batched journal writing remains the next unrelated hot-path
architecture milestone.

## Measurements

Repeated local ReleaseFast runs on the development machine after the
immediate fixes produced these ranges:

| Benchmark | Observed range |
| --- | ---: |
| daemon startup to authoritative ready probe | 2.21–3.37 ms |
| attached socket handshake | 0.39–0.54 ms |
| protocol resize encode/decode | 4.6–9.9 ns |
| in-memory journal append | 47–86 ns |
| eight-pane relayout | 53–86 ns |
| 120x40 single-cell ANSI diff | 20.1–20.3 us |

These figures are comparative, not SLOs; their spread also demonstrates why a
single CI sample is insufficient. The startup benchmark was corrected so
teardown is no longer charged to startup.

The table is also evidence of a measurement gap: protocol and layout are not
current bottlenecks. The original ANSI result scanned all 4,800 cells to find
one change, but did not include libghostty extraction, pane-to-outer frame
composition, socket framing, kernel writes, terminal parsing, or durable
journaling. The reported journal number measures only an in-memory append,
whereas production events perform filesystem I/O.

After row-damage propagation, a local 120×40 ReleaseFast comparison measured
approximately 17.7 us for the retained full-scan reference, 0.51 us for the
same one-cell diff constrained to its dirty row, and 1.3 us for row
composition, diff serialization, and presented-frame commit together. These
remain machine-local comparative figures; extraction and transport phases are
still absent.

## Hot-path analysis

### Input and durability

The socket client already sends input in chunks of up to 4 KiB (and the wire
protocol permits 64 KiB), but the server previously split every chunk into
single bytes. `writeFocused` records `pane_input_accepted`, and a durable log
opens, appends, and closes `events.log` for every record. This made paste and
high-rate input syscall-bound and grew the in-memory event array per byte.

Batching ordinary runs fixes the worst amplification while preserving prefix
ordering. A prefix command still creates a natural batch boundary.

Remaining concerns:

- `events.log` is opened and closed for every domain event.
- The complete event history is retained in memory without compaction.
- Input acceptance is operational telemetry, not durable session state needed
  for reconstruction. Even batched, it should not share the strict mutation
  path by default.
- Every event reads both monotonic and wall clocks synchronously.

Recommended design: keep one append-only descriptor owned by `journal.Log`,
write serialized records through a buffered writer, define an explicit flush
policy, and separate reconstructive domain events from optional diagnostics.
If crash durability is required, group commit on a short interval is preferable
to an `fsync` per event. Document the loss window.

### Terminal extraction

`yam_vt_snapshot_dirty_grapheme_bytes` and `yam_vt_snapshot_dirty` traverse
dirty libghostty rows twice: first to size the UTF-8 buffer and then to copy.
The Zig boundary then translates every dirty cell. Scratch reuse removes three
alloc/free pairs per pane/frame, but two-pass extraction remains.

Recommended design: have the C adapter own a growable snapshot buffer and fill
it in one traversal, growing geometrically when needed. Expose dirty row spans
(or rectangles), not a terminal-sized sparse cell array. Keep all unstable
libghostty types inside this adapter.

### Composition and ANSI generation

At the time of the initial evaluation, dirty rows were captured into persistent
pane frames and then discarded: every render cleared and rebuilt the desired
frame, scanned every outer cell, and recopied all graphemes.

The implemented design now carries a row-damage map from snapshot extraction
through base restoration, overlay composition, ANSI comparison, and presented
frame commit. Graphemes live in replaceable row-local arenas; previous overlay
rows are restored before current overlays are applied; title output is tracked
independently; and adjacent changed spans retain ANSI style state. Attach,
resize, and layout changes still use the full-frame fallback.

The granularity deliberately remains whole rows. This matches libghostty's
native dirty reporting, makes overlay restoration explicit, and avoids the
complexity of arbitrary rectangle normalization. Finer cell spans would save
some composition work but should be attempted only if row-level measurements
show a meaningful remaining cost.

### Event loop and scaling

The single-threaded poll loop is a good correctness-first model. It serializes
PTY parsing, session mutation, and rendering without locks. It also provides
fairness through a total drain budget and one bounded PTY read per pane.

Scaling costs remain:

- The poll set is rebuilt every turn.
- Every pane in every window is registered and every pane is scanned for exit
  on every turn.
- `poll` is O(number of descriptors), even if one pane is active.
- PTY output is parsed in 4 KiB chunks, which is fair but may be too small for
  bulk output once rendering is incremental.

Do not replace this with multiple threads yet; locks around libghostty and
session state would add complexity before evidence demands it. First retain
poll arrays, eliminate redundant scans, and benchmark 1/8/32/128-pane cases.
If descriptor scaling becomes material, introduce a platform event backend
(kqueue/epoll) behind the existing ownership model.

### Transport and backpressure

The bounded one-transaction output policy is a strong design choice. While a
transaction drains, Yam retains semantic dirtiness rather than queueing stale
intermediate frames. This is the right form of frame coalescing.

Risks to address:

- Both protocol payload and pending output are capped at 64 KiB. A styled full
  redraw on a large terminal can exceed this and detach a healthy client.
- Client and server allocate temporary framing buffers for messages.
- `protocol.consume` memmoves the complete buffered suffix for every message,
  yielding quadratic copying for many coalesced frames.
- The client has no partial socket-write queue; it treats a short nonblocking
  write as an error.

Use a read cursor/ring buffer instead of front memmoves, support queued partial
writes in the client, and chunk or stream large presentation transactions
without losing atomic frame semantics. Bounds should derive from negotiated
geometry or use a small fixed number of bounded chunks, not assume every frame
fits in 64 KiB.

## Benchmark and observability plan

The benchmark suite should measure user-visible paths and distributions, not
only convenient pure functions.

Add these workloads:

1. **Input:** 4 KiB paste to PTY accepted, including durable logging policy.
2. **Render:** one dirty cell, one dirty row, full-screen scroll, and full
   redraw at 80×24, 120×40, and 240×70.
3. **Pipeline:** PTY write through libghostty, composition, protocol output,
   and client decode using a socket pair.
4. **Backpressure:** slow client while a pane continuously redraws; assert
   bounded memory and newest-frame recovery.
5. **Scale:** active and inactive windows with 1, 8, 32, and 128 panes.
6. **Idle:** detached and attached daemon CPU wakeups per second.
7. **Memory:** retained bytes after prolonged output and event-journal growth.

Report median, p95, and p99 over multiple samples, plus bytes emitted and
allocations/op where possible. Warm up libghostty and allocators before timed
samples. CI should preserve machine metadata and compare against a rolling
baseline with a noise allowance; a table with no regression threshold is
informational only.

Before choosing numeric targets, establish product SLOs. Suggested categories
are keystroke-to-PTY latency, PTY-output-to-client latency, sustained output
throughput, idle CPU, attach latency, and maximum retained memory. Optimize
against those SLOs rather than isolated ns/op figures.

## Prioritized roadmap

### P0 — completed in this evaluation

- Batch ordinary input up to mux-prefix boundaries.
- Reuse per-pane snapshot extraction buffers.
- Correct startup benchmark timing.

### P1 — in progress

- [x] Add full-scan, dirty-row, and incremental semantic render-pipeline benchmarks.
- [x] Carry dirty-row information from snapshot through compositor and ANSI output.
- [ ] Add PTY/libghostty extraction and socket-client phases to the render benchmark.
- Make durable logging persistent/buffered and remove input telemetry from the
  reconstructive event stream.
- Add partial-write queues and cursor-based protocol receive buffers.
- Remove unchanged title/cursor control sequences.

### P2

- One-pass C snapshot extraction with adapter-owned buffers.
- [x] Row-oriented frame storage/arenas so replacing a row does not append
  forever or require whole-frame compaction.
- Geometry-aware output chunking and negotiated transport limits.
- [x] Retain ANSI style state across changed spans; continue optimizing only
  when profiles justify more complex transition generation.

### P3 — only after measurement

- kqueue/epoll backend for very large pane counts.
- Worker threads for serialization or persistence, provided ownership and
  ordering can remain explicit. Do not parallelize libghostty/session mutation
  speculatively.

## Invariants to preserve

Performance work must not weaken these properties:

- only Yam writes the outer terminal;
- libghostty remains authoritative for pane terminal semantics;
- one event-loop owner mutates session and pane state;
- frames are ordered and never partially superseded on the terminal stream;
- client backpressure remains bounded;
- attach/resize can always request a known-correct full redraw;
- pane input and mux commands retain byte ordering;
- unstable libghostty API details remain behind the C/Zig adapter boundary.
