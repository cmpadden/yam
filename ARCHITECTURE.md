# yam architecture

A session daemon owns the window and pane layout, the PTYs, and the live terminal
state. Each pane is emulated by libghostty. An attached client sends input and
terminal dimensions and receives the composed terminal display. Local control
commands talk to the daemon without replacing the attached client.

## Durability and recovery

Client disconnects leave the daemon and its pane processes running. New sessions
commit mux metadata as flushed JSONL transactions. After the daemon dies,
attaching to a snapshotted session rebuilds committed state from a checkpoint
plus its journal tail, or from complete new-format history if the checkpoint is
missing or corrupt.

Recovery starts **fresh shells**, not the former commands or processes. Terminal
input, terminal contents, and external effects are not replayed or undone.

An exclusive persistent owner lock protects history independently of runtime
metadata. Incomplete final transactions are discarded; corrupt complete facts,
invalid watermarks, and uncertain writes fail closed. `yam session inspect`
exposes recovery status and retry sequence information. Checkpoints flush their
journal first; file and directory sync and ordered deletion cleanup use the
filesystem's `fsync` contract. Physical power cuts and disk loss are not covered
by the tests.

Events are stored under `~/.yam/sessions/<generated-id>/events.log`. History is
retained up to **16 MiB per session**, with space reserved for deletion; capacity
errors never silently drop facts. The in-memory event view is bounded.
`yam session delete <id>` also cleans up retained offline sessions. Legacy TSV
logs remain readable, but old snapshot-only histories do not retroactively
acquire complete replay guarantees.
