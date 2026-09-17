# Testing strategy

`zig build test` is the complete required test target. It deliberately uses a
small number of tests at each layer so that a behavior is asserted at the
lowest layer that owns its contract, then exercised once through the daemon.

| Layer | Scope | Primary modules |
| --- | --- | --- |
| Unit | Pure state transitions, bounds, and serialization | `frame`, `layout`, `window`, `session`, `modal`, `config`, `output_queue`, `protocol`, `journal` |
| Boundary | Filesystem and Unix-domain socket contracts | `transport`, `durability`, `registry` |
| Integration | Framed attach/detach, retained state, metadata publication, lifecycle cleanup | `server`, `daemon` |
| Compile coverage | Every production Zig module is imported by `src/tests.zig` | all `src/*.zig` production modules |

## Rules

- Add a unit test when a module owns a deterministic transformation or state
  transition. Test its public contract, not its implementation details.
- Add a boundary test for a C/OS failure mode or serialization contract that
  cannot be proven by a unit test.
- Add one daemon/server integration test only for a cross-module user-visible
  flow. Do not duplicate the same assertions in the lower layer.
- Keep tests hermetic: use generated IDs or clean up every runtime/state file
  with `defer`. Do not depend on an interactive terminal, a user's shell
  configuration, network access, or test execution order.
- Update `src/tests.zig` whenever a production module is added. This makes a
  missing import a reviewable change and ensures the full production graph is
  compiled by `zig build test`.

The suite provides behavioral coverage, not a numeric line-coverage claim.
The PR gate runs formatting, a Debug build, and this full target on Linux.

## Performance benchmarks

Run `zig build benchmark` measures common hot paths in `ReleaseFast`: protocol
resize framing, in-memory journal append, an eight-pane relayout, a full-frame
single-cell ANSI scan, the same diff constrained to one dirty row, and the
incremental row compose/diff/commit pipeline on a 120×40 frame. It also
measures two end-to-end
daemon lifecycle paths: **startup to ready** covers daemon construction,
listener/metadata setup, first PTY/libghostty startup, and an authoritative
ping; **attach handshake** covers a socket connection, valid attach frame, and
the daemon acknowledgement after the daemon is already ready. The command
reports ns/op and ops/s, uses a monotonic clock, and prevents the optimizer
from removing the work. It is a comparative regression tool, not a latency
SLO: compare results on the same machine, because shared CI runners are noisy.
For pull requests, CI checks out the base revision separately, warms both
benchmark binaries, then collects four measured runs per revision in balanced
ABBA order on the same runner. The workflow summary and sticky `Performance
benchmarks` comment show median [min, max] ns/op, percentage change, and whether
the observed ranges overlap. This controls first-run cache warming and reduces
order/thermal bias, but overlapping ranges remain inconclusive rather than a
claimed regression or improvement. Push builds show the current revision's
single table. Fork PRs retain the workflow summary but cannot receive a comment
because their GitHub token is read-only.
