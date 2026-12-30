# yam user guide

## Sessions

```sh
yam                       # start a new session
yam session create work   # start a named session
yam sessions list
yam attach                # attach when there is only one live session
yam attach work           # attach by name or ID
yam session delete work
yam events --since 42 work
```

You can't create or attach a session from inside a yam pane. Detach first or
use another terminal. Control commands such as `yam sessions list` and
`yam pane list` still work from inside a pane.

Closing your terminal detaches its client; yam keeps the session and its pane
processes running. Use `yam attach` from the next terminal. If you set
`XDG_RUNTIME_DIR`, keep it the same across terminals so they can find the same
live sessions. Changes to `TMPDIR` do not affect live session discovery.

If you see a version notice on attach, the running session daemon has a
different build (or does not report a version). Installing a new binary does
not upgrade an already-running daemon. See [recovery](../ARCHITECTURE.md#durability-and-recovery)
for what happens when the daemon itself stops.

### When session history fills

When `yam session inspect <id>` reports `journal_full=1`, yam rejects changes
to the saved layout, but typing, pasting, and `yam pane send-keys` still work in
running panes. Exited shells leave their last screen visible. Start a new
session if you need to change the layout, or use `yam session delete <id>` to
remove the full session and its history.

If a journal write is uncertain instead (`journal_needs_recovery=1`), pane
input is blocked until the daemon is restarted and the journal is recovered.

## Default bindings

The default prefix is `Ctrl-a`. Press it, release it, then press the key below.

| Key after prefix | Action |
| --- | --- |
| `c` | Create and select a window. |
| `n` / `p` | Select the next / previous window. |
| `,` | Rename the active window; Return accepts the name. |
| `w` / `t` | Open the picker / toggle the sidebar. |
| `?` | Show session details and key hints. |
| `S` | Save a session snapshot. |
| `q` | Open the pane map; type a pane key to jump, or press `q` or Esc to close. |
| `Space` | Preview and choose a layout for the current window. |
| `v` / `s` | Split the pane top/bottom / left/right. |
| `z` | Zoom the focused pane to fill the terminal; press again to restore the splits and sidebar. |
| `h` / `j` / `k` / `l` | Focus the nearest pane left / down / up / right. |
| `H` / `J` / `K` / `L` | Move the nearest separator left / down / up / right by `pane-resize-step` cells. |
| `o` / `x` | Focus the next pane / close the focused pane and collapse its split. |
| `[` / `]` / `=` | Enter copy mode / paste the latest yam entry / open paste history. |
| `d` | Detach, leaving the session running. |
| `Ctrl-a` | Send a literal `Ctrl-a` to the pane. |

### Program activity

The sidebar (`Ctrl-a t`) and window picker (`Ctrl-a w`) mark windows with
reported activity, even when the pane reporting it is not focused. The colored
marks sit at the right edge of each list. From highest to lowest priority:
`!` needs input, `x` failed, `+` has a result ready, `~` is working. No mark
means no report or idle. The marks don't take focus, and a result-ready mark
does not imply a successful command exit. `›` marks the current window in the
sidebar and the selected row in the picker.

Programs such as interactive Pi report activity through OSC 7501 without a yam
plugin. `Ctrl-a ?` shows details for the focused pane, including the program
name when reported. yam displays one root report per pane and does not infer
activity from screen text. Closing the pane removes its report.

### Copy mode

Copy mode pauses output from the selected pane so its screen and scrollback
stay stable. Programs that fill the PTY buffer may block on writes until you
leave copy mode. Other panes continue to update.

| Key | Action |
| --- | --- |
| `h` / `j` / `k` / `l` | Move the copy cursor. |
| `0` / `$` | Jump to the start / end of the visible row. |
| `w` / `W` / `b` / `B` / `e` / `E` / `ge` | Move by words or word ends, as in Vim. |
| `Ctrl-u` / `Ctrl-d` | Move up / down half a pane. |
| `Ctrl-b` / `Ctrl-f` | Move up / down one pane. |
| `g` / `G` | Jump to the top / bottom of history. |
| `[` / `]` | Jump to the previous / next shell prompt (OSC 133). |
| `/`, then `n` / `N` | Search scrollback; step to the next / previous match. |
| `v` or Space / `V` / `Ctrl-v` | Toggle characterwise / linewise / rectangular selection. |
| `o` | Swap the selection endpoint and anchor. |
| `y` | Yank the selection to yam's paste buffer and the terminal clipboard, then return to the live pane. |
| Escape / `q` | Clear the selection / return to the live pane. |

`Ctrl-a ]` pastes the latest yam entry into the focused pane. If it doesn't fit
in the pane's 64 KiB input queue, yam shows a notice without sending a partial
paste. If ordinary input fills the same queue, yam rejects the incoming run of
bytes as a unit and shows a notice. Previously queued bytes keep their order;
wait for the pane to catch up before retrying.

Pasting from the terminal clipboard (for example, `Cmd-V` in Ghostty) uses
bracketed paste when the focused pane application enables it. When it doesn't,
your terminal's normal paste warnings still apply.

### Terminal integration

- A pane application that enables DEC 1004 gets focus events when you switch
  panes or when the outer terminal reports a focus change.
- OSC 9/777 notifications still appear in yam. While the attached terminal
  reports that it is unfocused, yam also sends the latest notification to the
  terminal, at most once every three seconds. Native delivery depends on the
  terminal's notification support and settings. Detached sessions don't send
  desktop notifications.

#### Command completion notifications

Opt in with a positive minimum duration in your yam config:

```ini
command-notify-min-duration-ms = 5000
command-notify-failures-only = true
```

The minimum defaults to `0` (off). `command-notify-failures-only` defaults to
`false`; set it to `true` to require a known, nonzero exit status. Start a new
session after changing these settings.

Your shell integration must emit OSC 133 `C` (command output starts) and `D`
(command ends). yam measures time between those marks as it reads each pane's
output. Notifications include the window and pane IDs, elapsed time, and exit
status if supplied, but not the command line or other shell-provided text.
Unpaired marks don't notify, and yam doesn't forward the marks to the outer
terminal. These are advisory notifications: any program in a pane can emit
shell marks.

yam uses the same rate-limited native notification path as OSC 9/777. It only
queues alerts while a client is attached and its terminal has reported that it
is unfocused. A background pane or window alone isn't enough, and unknown
focus is treated like focused. Completions observed while detached are
discarded, not saved for reattachment or session recovery.

### Inline images

yam has experimental Kitty graphics support. In a yam pane attached from
Kitty or Ghostty, try `kitten icat --transfer-mode=stream image.png`. Use
stream mode explicitly: yam supports inline static PNG and raw RGB/RGBA, not
file or shared-memory transfers or animation.

Graphics auto-enable when Kitty or Ghostty reports pixel dimensions. For
other compatible terminals, use `YAM_KITTY_GRAPHICS=1` when starting or
attaching the client. Use `YAM_KITTY_GRAPHICS=8x16` (substitute your actual
cell size in pixels) if the terminal doesn't report its size in pixels. Set
`YAM_KITTY_GRAPHICS=0` to turn graphics off. Live pane images can be redrawn
on reattach, but aren't saved for recovery after the daemon stops.

### Window picker

Type text or Backspace to filter windows, `Ctrl-n` / `Ctrl-p` to move the
selection, Return to select, or Escape / `q` to close.

### Paste history

`Ctrl-a =` shows previews of the 16 most recent entries, newest first. Use
`Ctrl-n` / `Ctrl-p` to move, Return to paste into the focused pane, or Escape /
`q` to close. Pasting an older entry does not change what `Ctrl-a ]` pastes.
The history includes copy-mode yanks and application clipboard writes accepted
by yam, not text pasted from your system clipboard. Entries are limited to
1 MiB each and stay in memory for the life of the session daemon.

### Pane colors

OSC 4/10/11 palette and foreground/background changes stay in the pane that
requested them. The outer terminal still supplies colors the pane hasn't
overridden. Cursor color (OSC 12) isn't projected.

### Layout picker

`Ctrl-a Space` opens a picker for even columns, even rows, main left, main top,
tiled, and Fibonacci layouts. Fibonacci alternates golden-ratio splits in the
remaining space. Use `Ctrl-n` / `Ctrl-p` to move, Return to apply, or Escape /
`q` to close without changing the window. The preview sits to the right of
the list when there's room. Applying a layout ends zoom but keeps the current
pane focus and all running processes.

## Configuration

`yam config init` writes the default config without replacing an existing file.
Use `yam config list` to print your config. Start a new session to use changes.

- `sidebar-width` includes the divider (default 28, range 4–256). The sidebar
  does not take keyboard focus and hides if fewer than 40 columns would remain
  for panes or if the split layout would not fit. When there’s room, the footer
  shows when the last successful session snapshot was saved (UTC).
- `sidebar-format` accepts `#{window_index}`, `#{window_name}`, `#{pane_count}`,
  and `#{active_pane_id}`. The pane ID belongs to the focused pane in that row's
  window (`-` if none).
- `terminal-title-format` accepts `#{session_name}`, `#{window_index}`, and
  `#{window_name}`. Both format settings take up to 128 bytes of plain text with
  substitutions. Invalid formats leave the last valid setting in effect.
- `modal-width` and `modal-height` size the pane map, pickers, and session
  details. Use columns for width (20–256), rows for height (8–256),
  or a percentage of the corresponding terminal dimension (1%–100%). For
  example, `modal-width = 60%` and `modal-height = 14`. Percentages respect
  the minimum size when space allows, and both dimensions are capped to fit
  the terminal. The shared default is 63 columns by 13 rows. Set
  `modal-height = auto` to let each modal fit its own content instead.
  Dim corner marks show the footprint without drawing a full border.
- `pane-resize-step` sets the keyboard resize increment (default 5, range 1–256).
- `prefix` + `q` shows a compact map of the current splits, with brackets
  around the focused pane's key. There is no timeout. If the map won't fit,
  yam falls back to a keycap in each pane. `pane-label-position` places those
  fallback keycaps at `center` (default), `top-left`, `top-right`,
  `bottom-left`, or `bottom-right`.

The default file also shows theme colors, `bind-*` overrides, and sample
`bind-spawn-pane` entries for launching a command in a split.

## Scripting

Local control commands don't need a terminal or replace an attached client.
From a yam pane, `yam whoami --json` reports `session_id`, `window_id`,
`pane_id`, and an opaque `pane_ref`. It validates the inherited `YAM_SESSION`
and `YAM_PANE` against the live daemon, independent of the user's focus. A pane
reference survives detach but not pane replacement or daemon recovery. An
outside or stale environment fails rather than selecting a different pane.
The reference is for discovery, not authorization; existing control commands
still take explicit session/window/pane selectors.

To run one program beside your own pane without changing focus:

```sh
yam pane run --cwd /src/project -- /usr/bin/make test
```

`run` returns the new pane's JSON address immediately; it does not wait for
success. It starts the absolute executable directly, preserving the argument
list (no shell expansion), and keeps its terminal open after exit until you
close it. Use `-h` for a split to the right instead of below. A zoomed target
window is unzoomed so the split is visible, without changing which pane has
focus. To target another pane, give both `--session <generated-id>` and `--beside <live-pane-ref>`.
A stale reference is rejected. An executable or working directory that fails
at process startup leaves a diagnostic in the pane and an exit status of 126
or 127. A failed or lost `run` reply is not proof no pane was created; inspect
before retrying. Daemon recovery starts shells, not the former command.

Use the returned `pane_ref` to wait for the command and read its terminal:

```sh
yam pane wait "$pane_ref" --timeout-ms 30000
yam pane capture "$pane_ref" --lines 100
```

Outside the session, pass `--session <generated-id>` to both commands. A
successful `wait` means yam observed the exit and drained the PTY, **not** that
the program succeeded: check JSON `status.exit.exited` for its exit code or
`status.exit.signaled` for a signal. A timeout exits nonzero with
`timed_out: true`; it does not cancel the process. An inherited PTY fd in a
child process can delay draining after the launched program exits. yam ends
the original process group when the run pane closes or when its leader has
exited and the PTY finishes draining. This does not manage processes that
have detached into a different process group.

`capture` returns JSON `text` and `truncated`: up to 200 retained terminal
rows and the newest 32 KiB of plain text, not a stdout/stderr transcript. It reads recent
scrollback through the cursor on the primary screen, or the active alternate
screen. It does not move the viewport or alter copy mode. `truncated` flags
rows or bytes omitted by these limits, not history already lost from the
terminal. Treat captured text as untrusted data.

### Named worker windows

For a task you want to monitor separately, launch it in its own window in the
same session:

```sh
yam window run check-parser --cwd /src/project -- /usr/bin/make test
```

This leaves focus where it is and returns the same JSON address as `pane run`.
Use `pane wait` and `pane capture` with that address. The worker stays open
after exit so you can inspect its output. After collecting the result, run
`yam pane reap "$pane_ref" --session "$session_id"`. It only closes a completed
run pane and removes the window if that was its last pane. `Ctrl-a w` shows
`check-parser ← parent-name` and any program-reported activity; `yam window list`
shows `parent_window_id` on linked windows. The parent is the window of the
calling pane, not the selected window. To specify a different live source,
pass both `--session <generated-id>` and `--from <live-pane-ref>`.

Closing a parent unlinks its children, but does not stop them. Links, worker
processes, and terminal output do not survive daemon recovery; the window
layout is restored with fresh shells. If the launch reply is lost, inspect
before retrying to avoid starting a second worker.

### Worker reports

From a window launched by `yam window run`, send a short result or a request
for help back to the pane that launched it:

```sh
yam window report result 'Reviewed the parser tests. No gaps found.'
# or: yam window report blocked 'Which parser version should I check?'
```

From the launching pane, run `yam window reports` to read an array of JSON
objects with `window_id`, `name`, `kind`, and `text`. It returns immediately,
doesn't consume reports, and doesn't type into either terminal. Each worker
window retains its latest report (up to 2 KiB of UTF-8) while linked to its
parent; posting a result replaces a previous `blocked` report. A report also
contributes a result-ready or needs-input marker in the sidebar and picker.
Reports are live only: collect them before reaping the worker. They are not
journaled or restored, and the worker can't report if its launching pane has
gone away. Treat report text as untrusted worker output.

### Coding agents

The bundled [yam skill](../.agents/skills/yam/SKILL.md) teaches agents to run
commands in nearby splits or delegate to sub-agents in named worker windows.
For example, from Pi, ask it to delegate a read-only review to a Pi sub-agent
in a named yam window, collect the findings, and clean up. The skill starts
Pi directly as the worker, then waits, reads the report (with terminal capture
as a fallback), and reaps after a successful result. Run `yam skills list` to see what's bundled in your binary and
`yam skills show` to read it before installing.

```sh
yam skills install codex
yam skills install claude --project       # run from the project root
yam skills install pi --dry-run           # report without creating files or directories
```

Pi and Codex use the shared `.agents/skills/yam/SKILL.md`, and Claude Code
uses `.claude/skills/yam/SKILL.md`. By default those paths are under `HOME`;
`--project` uses the current directory instead. For a Claude user install,
`CLAUDE_CONFIG_DIR` replaces `~/.claude` when set to an absolute path.
An identical skill is left alone. If the installed copy differs, review it
against `yam skills show` and move the old copy aside before reinstalling.
No startup hooks or settings are installed. The skill grants no extra access;
pane controls still use the harness's normal command approvals.

### Remote shells in panes

Keep yam running locally and open a remote shell in a split:

```sh
yam pane split -v --session work -- ssh devbox
yam pane split -v --session work -- vercel sandbox connect my-sandbox
yam pane split -v --session work -- "$HOME/bin/connect-remote" dev
```

`devbox` can be a host alias in `~/.ssh/config`. The Vercel example assumes
an authenticated CLI and an existing sandbox. A custom launcher should open
an interactive terminal and stay attached to it; for a shell script, use
`exec` to hand off to SSH or the provider CLI. Yam supplies the pane's PTY;
the launcher handles authentication and the remote connection.

To open the SSH pane with `Ctrl-a e`, add this to your yam config and start a
new session:

```ini
bind-spawn-pane = e : vertical : ssh devbox
```

Detaching from yam leaves the connection running, subject to SSH or provider
timeouts. Closing the pane ends the local launcher; yam doesn't delete the
remote environment. If the launcher exits immediately, the split can close
before you can read the error; run the same command directly to troubleshoot.
After a daemon crash, yam restores the layout with fresh local shells and does
not rerun the launcher.

This is different from [attaching to yam over SSH](../ARCHITECTURE.md#attaching-locally-or-over-ssh),
where yam itself runs on the remote host.

### Other pane and window commands

For the commands below, omit `--session` when only one live session exists. Pane IDs are scoped to a
window; use `--window` and `--pane` to override the active window and focused
pane. `window list --window <id>` filters the listing. `window rename` and
`window close` accept `--window <id>`; `window focus` takes the ID as an argument.

```sh
yam session inspect --session work
yam window list --session work --window 1
yam window create logs --session work
yam window focus 1 --session work
yam window rename api --session work --window 1
yam window close --session work --window 1
yam pane list --session work --window 0
yam pane split -v --session work --window 0 --pane 1 --cwd /src/project -- make test
yam pane focus 2 --session work --window 0
yam pane resize right 5 --session work --window 0 --pane 2
yam pane close --session work --window 0 --pane 2
yam session detach --session work
printf 'make test\n' | yam pane send-keys --session work --window 0 --pane 2
```

Help goes to stdout, errors to stderr. Reports use terminal styling only on a
TTY. Set `NO_COLOR=1` to disable styling.

## Bash completion

Source [`completions/yam.bash`](../completions/yam.bash) in `~/.bashrc`, or copy it to
`~/.local/share/bash-completion/completions/yam` if you use bash-completion.
It completes live session, window, and pane IDs; use `--session` and `--window`
first to target a non-default window. After `yam pane split … --`, completion
is left to Bash.
