<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art wicker basket of yams">
  <p align="center"><em>yam - yet another multiplexer</em></p>
</p>

# yam

`yam` is an experimental terminal multiplexer written in Zig composing PTY-backed panes using libghostty as the emulation engine.

## Build

Requires Zig **0.17.0+** (pinned to **0.17.1** in the project Nix flake).

The project [Nix flake](flake.nix) provides that compiler and `just`; CI runs
inside the same development shell:

```sh
nix develop
zig version # 0.17.1
just run
just build
just test
just verify
just install

# SIGKILL recovery test (requires Python 3; isolated temporary state)
zig build test-crash
```


### Bash completion

Source the completion script from this checkout in `~/.bashrc`:

```sh
source /path/to/yam/completions/yam.bash
```

Or, with `bash-completion` installed, copy it into its user completions
directory:

```sh
mkdir -p ~/.local/share/bash-completion/completions
cp completions/yam.bash ~/.local/share/bash-completion/completions/yam
```

Completion offers yam commands/options and queries the running CLI for live
session, window, and pane IDs. For pane commands, specify `--session` and
`--window` first when you want suggestions from a non-default target. After
`yam pane split ... --`, command completion is left to Bash.

### Help and output

Run `yam --help` for a quick start, or `yam pane --help` (and likewise for
other commands) for syntax and flags. Help goes to stdout, errors to stderr.
Help and session/event reports use terminal styling only on a TTY. Set
`NO_COLOR=1` to disable it. Piped reports keep their plain table format.

### Sessions

```sh
# create a new session, even if one already exists
yam

# create named session
yam session create <name>

# attach the only live session
yam attach

# list sessions, then attach or delete a specific live or snapshotted session
yam sessions list
yam attach <name-or-id>  # yam session attach also works
yam session delete <name-or-id>

# view event log
yam events <name,id>
yam events --since 42 <name,id>
```

You can't create or attach a session from inside a yam pane. Detach first or
use another terminal. Control commands like `yam sessions list` and
`yam pane list` still work from inside a pane.

An attach notice appears briefly if the running daemon has a different build
version or doesn't report one. Installing a new yam binary does not upgrade
already-running daemons.

Events are retained under `~/.yam/sessions/<generated-id>/events.log`.

#### Durability

Client disconnects leave the daemon and its pane processes running. New sessions
commit mux metadata as flushed JSONL transactions. After daemon death,
Attaching a snapshotted session rebuilds committed state from a checkpoint plus
its journal tail, or from complete new-format history if the checkpoint is
missing/corrupt.
Recovery starts **fresh shells**, not former commands/processes. Terminal input,
terminal contents and external effects are not replayed or undone.

An exclusive persistent owner lock protects history independently of runtime
metadata. Incomplete final transactions are discarded; corrupt complete facts,
invalid watermarks and uncertain writes fail closed. `session inspect` exposes
recovery status and retry sequence information. Checkpoints flush their journal
first; file/directory sync and ordered deletion cleanup use the filesystem's
`fsync` contract. Physical power cuts and disk loss are not covered by our tests.

History is retained up to **16 MiB per session**, with reserved deletion space;
capacity errors never silently drop facts. The in-memory event view is bounded.
`session delete <id>` also cleans up retained offline sessions. Legacy TSV logs
remain readable, but old snapshot-only histories do not retroactively acquire
complete replay guarantees.

### Scripting

Local control commands talk directly to the daemon; they neither require a
terminal nor replace an attached client. With one live session, `--session` may
be omitted. Pane IDs are scoped to a window; pane commands default to the
active window and focused pane, or accept `--window <id>` and `--pane <id>` to
target explicitly. `window list --window <id>` filters the listing; window rename/close accept
`--window` to target an existing window. Create/focus take the window identity
as their operation argument.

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

### Bindings

| Binding | Behavior |
| --- | --- |
| `Ctrl-a c` | Create and select a new one-pane window. |
| `Ctrl-a n` / `Ctrl-a p` | Select the next / previous open window. |
| `Ctrl-a ,`, then type a name and Return | Rename the active window. |
| `Ctrl-a w` | Open the current-session window picker. |
| `Ctrl-a t` | Toggle the left-hand window sidebar. |
| `Ctrl-a ?` | Show session details and a bindings reference. |
| `Ctrl-a q` | Show temporary pane labels; type a label key to focus that pane. |
| `Ctrl-a v` | Split the focused pane top/bottom (`tmux split-window -v`). |
| `Ctrl-a s` | Split the focused pane left/right (`tmux split-window -h`). |
| `Ctrl-a h` / `Ctrl-a l` | Focus the nearest pane to the left / right. |
| `Ctrl-a j` / `Ctrl-a k` | Focus the nearest pane below / above. |
| `Ctrl-a H` / `Ctrl-a L` | Move the nearest vertical separator left / right by `pane-resize-step` cells. |
| `Ctrl-a J` / `Ctrl-a K` | Move the nearest horizontal separator down / up by `pane-resize-step` cells. |
| `Ctrl-a o` | Focus the next pane. |
| `Ctrl-a x` | Close the active pane and collapse its split. |
| `Ctrl-a [` | Enter copy mode for the focused pane. |
| `Ctrl-a ]` | Paste yam's most recently yanked selection into the focused pane. |
| `Ctrl-a d` | Exit yam and restore the outer terminal. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

The sidebar highlights the active window without taking keyboard focus. It
reserves `sidebar-width` columns, including its divider (default 28, range 4–256).
It temporarily hides if this would leave fewer than 40 columns for panes or if
the split layout would no longer fit.
Use the usual window bindings or picker to switch windows. Customize the row text
with `sidebar-format`, for example `#{window_index} #{window_name} [#{pane_count}] p#{active_pane_id}`.
`window_index` is yam's window number; `active_pane_id` is the focused pane in
that row's window (`-` if none). Formats are plain text with substitutions, up
to 128 bytes before expansion. An invalid format leaves the previous valid
setting (or the default) in effect. Highlighting and clipping are unchanged.

#### Copy Mode

| Binding | Behavior |
| --- | --- |
| `h` / `j` / `k` / `l` | Move the logical cursor left / down / up / right. |
| `0` / `$` | Move to the start / end of the visible row. |
| `w` / `W` / `b` / `B` / `e` / `E` / `ge` | Move to the next word, next full word, previous word, previous full word, word end, full word end, or previous word end. |
| `Ctrl-u` / `Ctrl-d` | Move up / down half a pane. |
| `Ctrl-b` / `Ctrl-f` | Move up / down one pane. |
| `g` / `G` | Move to the top / bottom of history. |
| `[` / `]` | Jump to the previous / next shell prompt (OSC 133). |
| `/` then `n` / `N` | Search scrollback and step to the next / previous match. |
| `v` or Space | Enter or leave characterwise visual selection. |
| `V` | Enter or leave linewise visual selection. |
| `Ctrl-v` | Enter rectangular visual selection. |
| `o` | Swap the active selection endpoint and anchor. |
| `y` | Yank the active selection into yam's paste buffer and the terminal clipboard; remain in copy mode. |
| Escape | Clear the active selection and remain in copy mode. |
| `q` | Return to the live pane viewport without yanking. |

#### Picker

| Binding | Behavior |
| --- | --- |
| text / Backspace | Filter named windows. |
| `Ctrl-n` / `Ctrl-p` | Move selection. |
| Return / Escape / `q` | Select / cancel. |

### Configuration

`$XDG_CONFIG_HOME/yam/config` (or `$HOME/.config/yam/config`):

`pane-resize-step` sets the keyboard resize increment (1–256 cells, default 5).
`terminal-title-format` sets the outer terminal title and accepts
`#{session_name}`, `#{window_index}`, and `#{window_name}`. It uses plain text
with substitutions, like `sidebar-format`.

```ini
prefix = ctrl-a
# default-shell =
# default-command =
sidebar-format = #{window_index} #{window_name}
sidebar-width = 28
pane-resize-step = 5
terminal-title-format = yam: #{window_name}

# bind-spawn-pane = d : vertical : ssh devbox
# bind-spawn-pane = p : horizontal : cwd=/Users/me/src/project : ssh production.example

# theme
theme-pane-border = colour238
theme-pane-active-border = colour238
theme-modal-foreground = default
theme-modal-background = default
theme-modal-border = default
theme-modal-accent = default

# prefix commands
bind-detach = d
bind-new-window = c
bind-next-window = n
bind-previous-window = p
bind-rename-window = ,
bind-picker = w
bind-toggle-sidebar = t
bind-session-details = ?
bind-pane-labels = q
bind-scroll-mode = [
bind-paste = ]
bind-split-vertical = v
bind-split-horizontal = s
bind-focus-next = o
bind-focus-left = h
bind-focus-down = j
bind-focus-up = k
bind-focus-right = l
bind-close-pane = x
bind-resize-left = H
bind-resize-down = J
bind-resize-up = K
bind-resize-right = L

# modal bindings
bind-pane-label-cancel = escape
bind-picker-cancel = q, escape, ctrl-g
bind-picker-select = enter
bind-picker-backspace = backspace, delete
bind-picker-next = ctrl-n
bind-picker-previous = ctrl-p
bind-rename-accept = enter
bind-rename-cancel = escape, ctrl-c
bind-rename-backspace = backspace, delete
bind-scroll-half-up = ctrl-u
bind-scroll-half-down = ctrl-d
bind-scroll-up = k
bind-scroll-down = j
bind-scroll-left = h
bind-scroll-right = l
bind-scroll-line-start = 0
bind-scroll-line-end = $
bind-scroll-history-top = g
bind-scroll-history-bottom = G
bind-scroll-select = v, space
bind-scroll-select-line = V
bind-scroll-select-rectangle = ctrl-v
bind-scroll-clear-selection = escape
bind-scroll-yank = y
bind-scroll-cancel = q
```
