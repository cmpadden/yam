# Durable sessions daemon plan

V1 durability means that a session survives terminal-client detach and
reattach while its daemon remains alive. A daemon crash ends its session; V1
does not attempt process restoration, checkpoint recovery, or Ghostty snapshot
restore. This plan is completed strictly in order. A step is marked **COMPLETE** only
when its implementation is integrated, tested, committed, and pushed to the
PR branch. Do not start the next step while the current step is incomplete.

## 1. Server event-loop ownership — COMPLETE

Move all remaining live-loop state and behavior from `runtime.runSession` to
`server.Server`:

- listener/pending/active-client/PTY poll registration and polling;
- active attachment input reads and output flushing;
- pane PTY draining and queued pane-input flushes;
- child-exit and pane/window cleanup;
- prefix, picker, rename, scroll, focus, split, and pane-input dispatch;
- relayout/render scheduling and final stop/deletion lifecycle.

`runtime.zig` must become only the in-process terminal wrapper: TTY validation,
raw-mode and alternate-screen lifecycle, initial attachment construction, and
calling the server loop.

## 2. Live Unix-socket transport — COMPLETE

Integrate the existing listener/protocol into the server tick:

- poll listener, pending handshake, active client, and PTYs together;
- accept same-UID clients, expire pending handshakes, and validate/promote
  attach frames;
- process input, resize, detach, ping, and delete frames;
- send accepted/rejected/output frames with bounded backpressure handling;
- prove socket create → attach → detach → reattach with integration tests.

## 3. Independent daemon and terminal client — COMPLETE

Split daemon ownership from terminal-client ownership:

- daemon creates `Daemon`, listener, and detached `Server`, then runs the
  server loop without a terminal;
- terminal client enters raw/alternate-screen mode, attaches by socket,
  forwards input/resizes, decodes framed output, and restores terminal state;
- `Ctrl-a d` and client EOF detach only the client.

## 4. Registry discovery and stale cleanup — COMPLETE

Finish registry lifecycle integration:

- refresh metadata at creation, attach/detach, and window-count changes;
- complete `connect → same-UID verify → ping → accepted → close` probing;
- remove metadata only after failed probe and confirmed dead PID;
- preserve indeterminate records;
- expose discoverable live sessions to the CLI.

## 5. Persistent event journal — COMPLETE

Implement the optional retained canonical event log used by diagnostics and
`yam events`; it is not a crash-recovery mechanism:

- append-only journal under `~/.yam/sessions/<id>/events.log`, owner-only;
- append a canonical event before acknowledgement or in-memory publication;
- retain enough structured event detail for useful replay and diagnostics;
- define normal delete/last-window retention cleanup and an optional strict
  fsync policy without making per-keystroke fsync the default.

Do not add mux checkpoints, journal compaction, `GHOSTSNP` persistence, or
recovery readers in V1.

## 6. Lifecycle hardening — COMPLETE

Implement and test:

- delete process-group termination and final socket/registry/event-state
  cleanup;
- last-window socket/registry/event-state cleanup;
- listener error paths, bounded queues, resize/disconnect behavior, and full
  real PTY/socket acceptance coverage;
- explicit crash behavior: stale runtime metadata is cleaned only after a
  failed authoritative probe and confirmed dead PID; the crashed session is
  not advertised as recoverable.

## 7. Public CLI and event stream — IN PROGRESS

Implement:

```sh
yam
yam sessions list
yam session create [id]
yam session attach <id>
yam session delete <id>
yam events [<id>]
yam events --since <sequence> <id>
yam events --follow <id>
```

Bare `yam` creates/attaches when none exist, auto-attaches one session, and
shows a chooser for multiple sessions. `yam events` replays retained events,
then follows new events without a replay/subscribe race. Initial list/event
output remains tabular/text; no JSON contract is introduced yet.

## Deferred beyond V1: crash recovery

A future milestone may add atomic mux checkpoints, version-validated per-pane
`GHOSTSNP` snapshots, journal compaction, and checkpoint-plus-journal-tail
recovery. It must explicitly distinguish restored mux metadata from the
non-recoverable original pane processes; V1 makes no claim to restore shells,
editors, SSH sessions, or other child programs after daemon failure.
