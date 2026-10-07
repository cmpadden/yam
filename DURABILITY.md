# Durable mux state

## Supported contract

For sessions created by this implementation, a successful mux mutation is a
flushed, immutable transaction. After the daemon dies, `yam session restore`
reconstructs its committed windows, names, ordering, pane identities, layout
proportions and focus. Recovery creates **fresh shells** when the server starts.
A retained session has one exclusive kernel-locked owner, even if its runtime
registry is missing or a different runtime directory is used. Listener,
connection and PTY-master descriptors are close-on-exec so pane shells cannot
retain closed client connections or other panes' masters.

A write or sync failure has an uncertain outcome: the mutation might have reached
storage without being published or acknowledged. The journal is fenced against
further mutations and checkpoint publication until restart. Recovery retains a
complete valid transaction and discards a torn final transaction. It does not
reuse a committed sequence. Retry-safe control requests return their stored
outcome instead of repeating the mutation.

This is a bounded local-storage contract, dependent on the filesystem/device
honoring `fsync`, atomic rename and advisory locking. It is not replication or
protection against disk loss. Tests exercise process death and injected syscall
failures, not physical power cuts. Network filesystems with weaker locking or
sync semantics are outside the supported storage assumptions.

## Explicit non-guarantees

- Shell/editor/SSH memory, former pane processes, terminal output/scrollback and
  pending input are not restored. Terminal input is never journaled or replayed.
- Process execution and external side effects are not atomic with mux facts.
  Window/split preparation spawns a process before mux commit and terminates it
  on commit failure, but cannot undo effects it already performed. A retried
  committed request does not spawn that command again. A fresh recovered pane
  starts the configured shell, not the former custom command.
- Exactly-once submission applies only to supported mux mutations and a retained
  request envelope; it does not apply to `send-keys`, terminal keystrokes,
  attachment actions, deletion, or read-only commands.
- Deletion/final-window closure ends the session. Receipts are not retained after
  session removal; a retry then observes no live session, not an old receipt.
- No destructive rewind or historical fork CLI is implemented. History is kept
  for the retained session's lifetime, not silently rotated at capacity. Deletion
  or final-window closure ends that lifetime and removes its retained state.

## Storage and recovery

New writes are JSONL, **one transaction per physical line**, in
`~/.yam/sessions/<id>/events.log`. The shared Zig codec owns event types,
serialization, validation and legacy readers. JSON handles escaping; compact
closed-vocabulary detail strings remain values inside JSON. Each transaction
has a wire schema, first sequence, events, and an optional request receipt.

Mux-state transactions sync their journal file and parent directory before
in-memory publication/acknowledgement. Input/attachment/scroll bookkeeping is
buffered; a later mux commit flushes earlier records. Checkpoint publication
explicitly flushes the journal first, including buffered facts, so its
`applied_sequence` cannot outrun the flushed journal.

Checkpoints are derived projections. Restore validates their watermark as a
committed transaction boundary and applies whole transactions after it into
unpublished state. It rejects a checkpoint ahead of retained facts. Missing or
structurally invalid checkpoints can be rebuilt from complete new-format history,
including the journaled session name. Use the generated session ID when a missing
checkpoint prevents name-based discovery. Replay never appends events or performs
process/terminal effects; any failure discards the recovery candidate.

New writers exclusively create journals; they never append a second initial
history over an existing session. A kernel owner lock is held for the daemon's
lifetime, is close-on-exec, and is released by process death. Restore acquires it
before registry cleanup; offline deletion does likewise. Runtime metadata is a
discovery projection, not the ownership authority.

Checkpoint replacement uses a bounded reusable `checkpoint.tmp`, syncs its file,
renames it, then syncs the parent directory. A pre-rename failure preserves the
previous checkpoint; a post-rename sync failure is an uncertain outcome. Orphaned
temporary candidates are safely reused on the next publication.

Deletion first commits all window closures and session deletion together. Cleanup
unlinks and syncs the checkpoint before deleting its journal, then removes the
scratch file/owner-lock entry and syncs directory removal. It is idempotent and
production failures are reported. `yam session delete <id>` also supports retained
offline sessions without requiring successful replay, including corrupt/full
history, but never deletes a live locked session.

## Atomic transitions

- Window create/select, cross-window pane focus, final-pane window close and
  replacement selection commit their related facts in one transaction.
- Resize prepares a separate tree, commits resulting proportions, then installs
  it. Split prepares a separate tree and pane-registry capacity. Failures leave
  the old layout, focus and pane identities intact.
- Pane close/process exit records related lifecycle facts before removing live
  state. Deletion commits every window closure before destroying panes.
- Rename/focus publish after journaling. Post-commit presentation errors cannot
  roll back committed choices. Temporary command routing is not a durable window
  selection.
- Geometry uses root-first split traversal, not runtime node indices or terminal
  pixels. Replacement pane focus uses stable pane identities. One canonical tree
  copier is shared by prepared mutations and checkpoint serialization.
- Input prepares bounded capacity, records only its byte count, then enqueues
  bytes. Failed bookkeeping cannot leave rejected input queued for later delivery.

## Retry-safe scripting

Use `yam request <32-hex-id> <base-sequence> window|pane ...` for an initial
retry-safe mutation **and every retry**. Generate a unique ID and capture
`journal_next_sequence` from `yam session inspect` before the first attempt.
Persist the exact ID, sequence witness, selectors, operation and payload; do not
refresh the witness when retrying an uncertain result.

The receipt and mutation are written in the same transaction. It stores the
request ID, sequence witness, SHA-256 fingerprint of canonical command fields and
payload, and outcome. A repeated identical envelope returns the stored outcome
before resolving current targets. Reusing an ID for different data is rejected.
Successful no-op mutations store a flushed receipt too.

Supported mutations: pane split/focus/close/resize and window
create/focus/rename/close. Retry replies identify the affected target; closure
replies use the affected window and the no-pane sentinel, rather than an
incidental post-command selection. The client API is `requestControlRetry`.

The latest **256 receipts** are cached. On eviction, the minimum admissible
sequence witness advances; an unknown expired envelope is rejected rather than
silently executed again. Cached receipts can still answer retries with older
witnesses. The cache and expiry floor are rebuilt from retained transactions on
restart, independently of checkpoint age. There is no automatic input retry.

## Bounds and exhaustion

- Transactions: at most 32 events and 32 KiB serialized bytes.
- JSON parser scratch: 256 KiB; scan buffers are fixed-size.
- Retained journal: **16 MiB**, including a reserved 32 KiB final-deletion budget.
  Ordinary writes stop before consuming the reserve. Capacity rejection writes
  no bytes, does not fence the writer, and never drops historical facts. Start a
  new session or explicitly delete the full session; offline deletion remains
  available. Indefinitely long sessions/automatic history rotation are not
  promised.
- In-memory events: at most 512, plus bounded preparation capacity. Pruning
  removes whole transactions only after successful commit. Historical CLI reads
  still use retained disk history, not this recent-event cache.
- Windows: 16. Tree nodes: 256; historical nodes are compacted within the bound
  without reusing pane IDs. Identity exhaustion is an explicit error.
- Pending input: 64 KiB per pane with explicit backpressure.
- Checkpoints: 4 MiB. Recovery refuses oversized history before scanning; total
  work is bounded by retained file size, event/transaction size and layout limits.
  No unbounded archive chain or recovery queue is introduced.

## Compatibility

TSV schema 1/2 logs and mixed TSV/JSONL histories remain readable. Old splits lack
source identities; old resizes lack resulting geometry. Historical focused-pane
closure selected replacement focus by runtime node index, which compaction cannot
preserve. Recovery never guesses these missing facts. Version 1 checkpoints lack
a trustworthy journal watermark and retain explicit snapshot-only recovery. An unsupported legacy tail or missing
legacy projection fails closed. Legacy histories are not retroactively granted
the new durability contract; start a new session for complete new-format history.

## Validation

`just test` / `zig build test test-crash` runs both suites; CI does the same on
Linux and macOS. Python 3 is required for the subprocess suite.

Unit/integration tests cover codecs, invalid target/detail combinations, schema
rejection, each torn transaction prefix, mixed-format recovery, invalid watermark
boundaries, geometry/node compaction, allocation and publication rollback, input
backpressure, bounded retention/history, receipt conflict/expiry/reconstruction,
owner exclusion, ordered cleanup, and checkpoint flush ordering.

Thread-local, one-shot storage faults cover partial append, file/directory sync,
checkpoint pre/post rename, and cleanup after checkpoint removal. Injection hooks
are absent from the production executable.

`zig build test-crash` runs isolated subprocess scenarios:

1. SIGKILL during a torn append.
2. SIGKILL after flushed commit, before publication/acknowledgement.
3. SIGKILL after publication with a stale checkpoint.
4. SIGKILL before checkpoint rename, leaving an orphan candidate.
5. SIGKILL after checkpoint rename, before directory sync.
6. Missing checkpoint reconstruction from the log.
7. Corrupt checkpoint reconstruction from the log.
8. Live PTY daemon death, fresh-shell restore, CLI receipt retry/deduplication,
   exclusion with missing registry metadata, and durable deletion.

A real-terminal regression also verifies prefix-d exits and restores terminal
modes after plain attach, after splitting a pane, and after creating a window.
This catches inherited sockets preventing the client from receiving EOF.

Each metadata scenario verifies a second fresh-process restore and offline
cleanup too. Physical power-loss/device fault testing remains a validation
limitation, not a stronger hardware guarantee implied by these tests.

## Principles review

1. Immutable committed transactions own mux facts and request outcomes. Session
   values, checkpoints, registry records and recent-event/receipt caches derive
   from them. Legacy snapshot-only recovery is an explicit compatibility boundary.
2. Prepared values and capacity precede writes; successful publication is
   infallible. An uncertain writer is fenced. Composite lifecycle changes are
   one transaction, not synchronized independent writes.
3. Time is captured at the journal edge; filesystem effects have narrow C
   wrappers. Repair is startup-only with exclusive ownership. Buffered
   bookkeeping, expiry, backpressure, exhaustion and uncertain errors are
   observable. Process effects are explicitly non-transactional.
4. Writes, replay and CLI inspection use one event codec. Checkpoint header
   parsing and canonical tree copying are shared. Control operation identities
   and retry eligibility have one closed leaf registry, avoiding a dependency
   cycle between wire protocol and receipts.
5. Memory, serialized transactions, retained storage, layout, input and recovery
   work have explicit limits and independent tests. Preserving history at a hard
   capacity bound is chosen over silently deleting it for convenience.
