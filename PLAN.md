# Durable sessions daemon plan

This plan is completed strictly in order. A step is marked **COMPLETE** only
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

## 5. Persistent journal and checkpoints — IN PROGRESS

Implement durable state under `$XDG_STATE_HOME/yam/sessions/<id>/`:

- append-only canonical event journal, appended before acknowledgement;
- atomic mux-state checkpoints and per-pane `GHOSTSNP` snapshots;
- permissions, checkpoint cadence, degraded/strict durability policy, and
  journal compaction after verified checkpoints.

## 6. Recovery and lifecycle hardening — PENDING

Implement and test:

- checkpoint plus journal-tail recovery and snapshot version validation;
- known limits after a daemon crash when pane processes are gone;
- delete process-group termination;
- last-window socket/registry/state cleanup;
- listener error paths, bounded queues, resize/disconnect behavior, and full
  real PTY/socket acceptance coverage.

## 7. Public CLI and event stream — PENDING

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
