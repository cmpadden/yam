# yam architecture

## Live session

<p align="center">
  <img src="assets/yam-live-session.svg" width="720" alt="The client sends input over a Unix socket to the daemon, which writes it to the pane's PTY. The daemon emulates pane output with libghostty and sends the composed display back to the client.">
</p>

A session daemon owns the window and pane layout, the PTYs, and the live terminal
state. Each pane is emulated by libghostty. An attached client sends input and
terminal dimensions and receives the composed terminal display. Local control
commands talk to the daemon without replacing the attached client.

## Attaching locally or over SSH

<p align="center">
  <img src="assets/yam-connections.svg" width="640" alt="Locally, the yam client and daemon share your computer. Remotely, your computer connects over SSH and both yam processes run on the remote host. Their Unix socket stays on that host.">
</p>

The client and daemon always run on the same host; the Unix socket never crosses
machines. To attach to a session on another computer, connect to that host with
SSH and run `yam attach` there. SSH carries the terminal input and output, not
the yam socket protocol.

## Terminal appearance

On socket attach, yam asks the outer terminal for its default foreground and
background and subscribes to light/dark changes. Outer replies are consumed
before key dispatch, but never inside bracketed paste. On a change, yam asks
for fresh colors and installs them as libghostty defaults before notifying
subscribed panes. Pane-local color overrides still take precedence. The last
known defaults stay available to running panes while detached and are replaced
when the next client is probed. No appearance data is journaled, and the outer
ANSI palette is not inherited.

## Kitty keyboard input

Set `YAM_KITTY_KEYS=1` on the attaching client to try Kitty keyboard
input (requires a daemon that supports this attachment option). Yam queries the
outer terminal on its alternate screen and pushes only flag 1 (disambiguate)
after a valid response. If the probe goes unanswered, yam leaves the outer
keyboard mode unchanged. The client pops its push before leaving the alternate screen
on detach. Neither `TERM` nor terminfo changes.

Outside bracketed paste, yam decodes simple ASCII CSI-u key presses and uses
legacy bytes for its existing bindings. Libghostty re-encodes supported keys
for the focused pane: an app that sets the disambiguation flag can distinguish
Ctrl-I from Tab and Shift-Enter from Enter; without that flag those pairs fall
back to Tab and Enter respectively. Unrecognized and incomplete sequences
follow the existing byte-input path. This is not full Kitty protocol emulation:
ordinary byte input isn't upgraded, and release events, alternate keys,
associated text, and non-ASCII CSI-u are not translated. A pane's Kitty query
still reports its local emulator flags, not outer-terminal support.

## Kitty image presentation

Experimental Kitty graphics auto-enable on Kitty and Ghostty when the TTY
reports pixel dimensions, without a startup probe. Set `YAM_KITTY_GRAPHICS=1`
to opt in on other compatible terminals, `YAM_KITTY_GRAPHICS=8x16` to supply an
explicit cell size (in pixels), or `YAM_KITTY_GRAPHICS=0` to disable. Only inline
static PNG and raw RGB/RGBA are supported; file and shared-memory transfers
and animation are not.

Libghostty owns each live pane's image pixels and placements. Yam projects the
current viewport's placements into outer-terminal pixel coordinates, clips to
pane bounds, and uses the same overlay damage rows as the cell compositor to
hide obscured placements. Image bytes are borrowed only while building a frame;
the attachment retains only the placements it has queued under its own Kitty
IDs. A full redraw or new attachment rebuilds that projection. Neither image
bytes nor cell pixel dimensions are journaled.

The renderer bounds visible placements and pixels before encoding. An ANSI
transaction can span several bounded output frames, but clipboard and render
bytes never interleave mid-transaction. Only the terminal-facing client cleans
up those IDs before it leaves the alternate screen, including on daemon EOF.

## Durability and recovery

<p align="center">
  <img src="assets/yam-recovery.svg" width="720" alt="The daemon commits journal events and saves a metadata checkpoint to disk. On recovery, a new daemon loads the checkpoint and replays the journal tail.">
</p>

Client disconnects leave the daemon and its pane processes running. New sessions
commit mux metadata as flushed JSONL transactions. After the daemon dies,
attaching to a snapshotted session rebuilds committed state from a checkpoint
plus its journal tail, or from complete new-format history if the checkpoint is
missing or corrupt.

Recovery starts **fresh shells**, not the former commands or processes. Terminal
input (including paste and `send-keys`) goes to a bounded live PTY queue without
appending to the journal. Old input events are still readable. Terminal input,
terminal contents, and external effects are not replayed or undone.

An exclusive persistent owner lock protects history independently of runtime
metadata. Incomplete final transactions are discarded; corrupt complete facts,
invalid watermarks, and uncertain writes fail closed. `yam session inspect`
exposes recovery status and retry sequence information. Checkpoints flush their
journal first; file and directory sync and ordered deletion cleanup use the
filesystem's `fsync` contract. Physical power cuts and disk loss are not covered
by the tests.

Events are stored under `~/.yam/sessions/<generated-id>/events.log`. History is
retained up to **16 MiB per session**, including one transaction reserved for
explicit deletion. The first capacity rejection stops ordinary appends for that
daemon run (`journal_full=1` in `yam session inspect`), without fencing the
writer or rewriting history. The daemon rejects unrecordable mux changes, but
pane input still works. Clients can also attach, resize their view, scroll, and
detach without journaling those presentation events. An uncertain write
(`journal_needs_recovery=1`) still fences pane input. If a shell exits and cannot
be closed durably, yam reaps it and closes its PTY but retains its last terminal
view and layout until deletion or restart. The in-memory event view is bounded.
`yam session delete <id>` also cleans up retained offline sessions. Legacy TSV
logs remain readable, but old snapshot-only histories do not retroactively
acquire complete replay guarantees.
