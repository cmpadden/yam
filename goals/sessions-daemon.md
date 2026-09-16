# Durable sessions and daemon

## Goal

Make Yam sessions durable:

```text
session
└── ordered windows
    └── panes, layouts, PTYs, and libghostty terminal state
```

`Ctrl-a d` detaches the terminal client without stopping the session. Its panes
continue running and their PTYs continue draining. A later Yam invocation can
attach and render the retained terminal state.

## User interface

```sh
yam                         # create, attach one session, or choose among many
yam sessions list           # noninteractive list of live sessions
yam session attach <id>     # attach a specific session
yam session create [id]     # create and attach a session
yam session delete <id>     # terminate a session and its pane process groups
yam events [<id>]           # replay and tail the canonical event log
yam events --since <n> <id> # replay from a sequence, then tail
yam events --json <id>      # machine-readable JSON Lines event stream
```

Bare `yam` behavior:

| Live sessions | Behavior |
| --- | --- |
| none | Create a session and attach it. |
| one | Attach it. |
| multiple | Show an interactive session chooser. |

Session IDs should initially be generated, opaque, and stable for the server
lifetime (for example, `moss-7f4c91`). Friendly session naming is separate
future work.

## Ownership boundary

A durable session cannot be an existing terminal process left in the
background. The terminal client must be independent from the long-lived PTY
owner.

```text
terminal client                         session server
---------------                         --------------
raw mode / alternate screen             Session, windows, panes, layout
stdin and SIGWINCH                      PTY polling and pane input queues
terminal output writes                  libghostty terminal state
Unix-socket attach transport            detached PTY draining
```

Initial scope permits **one attached client per session**. An attach resizes the
session to that client terminal. On detach, the server retains the most recent
geometry, continues draining PTYs, and skips terminal rendering.

Multiple concurrent viewers require per-client viewports, rendering state, and
scroll state. Do not accidentally imply support for that in the first daemon
implementation.

## Transport and registry

Use owner-only Unix-domain sockets under:

```text
$XDG_RUNTIME_DIR/yam/
```

with a `$TMPDIR/yam-$UID` fallback when `XDG_RUNTIME_DIR` is absent. The root
and session paths must be mode `0700`/`0600` as appropriate.

Each live server publishes a socket and small metadata record containing at
least:

- session ID;
- server PID;
- creation time;
- window count;
- attached state.

The socket is authoritative. Listing and deletion must connect/ping first and
only remove stale metadata after failed connection plus dead-PID validation.

The client/server protocol needs messages for:

- attach handshake with protocol version and terminal dimensions;
- raw terminal input;
- resize;
- detach;
- ping/list metadata;
- delete;
- event replay from a sequence and live event subscription.

`yam events` connects to the authoritative server for live follow semantics.
It replays retained journal records before subscribing, so there is no
read/append race. `--json` is the stable automation contract. If compaction
has removed the requested prefix, the server returns the earliest available
sequence and the client reports it without silently skipping records.

Server-to-client output may initially be an ANSI byte stream because a session
has one client. Future multi-client work should use semantic frame updates,
not one shared ANSI stream.

## Canonical operation log

The session server is the sole state writer and already serializes all work in
one event loop. Treat that ordered loop as the message broker: do **not** add a
separate broker for local Unix-socket sessions. Every Yam-domain state
transition must become a versioned, monotonically sequenced canonical event.
Clients submit commands; the server validates them, mutates state, appends the
event, then acknowledges the command.

At minimum, record session creation/deletion; client attach/detach; resize;
window creation, selection, rename, and close; pane split, focus, close, and
child exit; and accepted pane input. Records include a sequence number, event
schema version, event kind, target window/pane where applicable, and monotonic
plus wall-clock timestamps.

Do not journal raw PTY output by default: it is unbounded, can contain secrets,
and is not a safe terminal-state recovery format. Pane input also commonly
contains secrets, so the default log records only that input was accepted and
its byte count—not its contents. Persisting replayable input is explicit future
work with a documented privacy policy and protected storage.

Use an append-only per-session journal and periodic atomic snapshots:

```text
$XDG_RUNTIME_DIR/yam/
  sessions/<id>.sock         # live transport, 0600
  sessions/<id>.meta         # live registry metadata

$XDG_STATE_HOME/yam/
  sessions/<id>/
    snapshot                 # latest atomically written checkpoint
    events.log               # append-only canonical event stream
```

`$XDG_RUNTIME_DIR` is correct for the live socket and registry but may vanish
at logout/reboot; it is not the only durable store. A snapshot plus subsequent
events must reconstruct mux-owned session/layout state. Full recovery of a
pane's libghostty state and child process after a daemon crash additionally
requires a supported terminal-state snapshot and is a separate capability to
validate. Until then, durability means surviving client detach and reattach for
the daemon lifetime, not crash-resuming arbitrary processes.

Append before externally acknowledging a state-changing command. Batch nearby
pane-input accounting records to avoid a disk flush per keystroke. A future
strict-durability option may fsync every acknowledged event; it must not become
the interactive default.

## Lifecycle rules

- `Ctrl-a d` closes the client connection and restores its terminal. It never
  destroys a pane, window, or session.
- Client EOF/crash is a detach.
- The server continues polling all PTYs while detached.
- A later attach forces a full redraw after applying client dimensions.
- Closing the last pane closes its window.
- Closing the last window terminates the server and removes registry entries.
- `yam session delete <id>` requests orderly pane process-group termination,
  removes registry state, and stops the server.
- A detached server must not retain stale outer-terminal output queues.

## Implementation milestones

1. **Runtime boundary and command log** — Extract the PTY/session event loop
   from raw-mode, stdout, and terminal-size ownership. Preserve current
   single-process behavior through an in-process transport. Define the typed,
   versioned operation vocabulary and route existing mux mutations through its
   single in-memory ordered log.
2. **Durable attach vertical slice** — Implement a Unix-socket server/client
   pair plus file-backed event journal and checkpoints in one complete create
   → attach → detach → reattach slice. Do not commit isolated
   socket/protocol/journal primitives before this milestone.
3. **Registry** — Publish, discover, validate, and clean session metadata.
4. **CLI** — Add bare-command discovery, chooser, `sessions list`, explicit
   attach/create, and delete.
5. **Recovery and hardening** — Replay snapshot plus journal for mux-owned
   state where safe; add stale registry cleanup, disconnect handling, process
   lifecycle handling, terminal resize coverage, and explicit input-log
   privacy/durability policy. libghostty terminal snapshots are available in
   the pinned dependency and must be checkpointed atomically alongside
   mux-owned state; they are format-versioned but currently lack a binary
   compatibility guarantee, so checkpoint readers must validate their
   embedded format version and fail safely.

## Acceptance tests

1. Bare `yam` creates and attaches when no sessions exist.
2. `Ctrl-a d` exits only the client; a child command continues running.
3. Reattach shows output produced while detached.
4. A single session is auto-attached by bare `yam`.
5. Multiple sessions produce a chooser; `yam sessions list` remains
   script-friendly.
6. `yam session delete <id>` kills pane process groups and removes its
   registry record.
7. Last-window exit removes the server and registry state.
8. Client EOF does not kill a session.
9. Resizing after attach correctly resizes panes and redraws the complete
   outer frame.
10. Every Yam-domain mutation produces one ordered canonical event; default
    input events contain only accepted byte counts, never input contents.
11. The durable vertical slice writes an append-only journal before
    acknowledging a state-changing client command and can load its latest
    valid checkpoint plus event tail for mux-owned state.
