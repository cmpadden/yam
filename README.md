<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art wicker basket of yams">
  <p align="center"><em>yam - yet another multiplexer</em></p>
</p>

# yam

`yam` is an experimental terminal multiplexer written in Zig composing PTY-backed panes using libghostty as the emulation engine.

## Build

Requires Zig 0.16.0 or newer:

```sh
just run
just build
just test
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

### Sessions

```sh
# create default session
yam

# create named session
yam session create <name>

# attach, restore a snapshotted workspace (with fresh shells), or delete
yam sessions list
yam session attach <name>
yam session restore <name-or-id>
yam session delete <name>

# view event log
yam events <name,id>
yam events --since 42 <name,id>
```

Events are retained under `~/.yam/sessions/<generated-id>/events.log`.

#### Durability boundary

Client disconnects leave the daemon and its pane processes running. New sessions
commit mux metadata as flushed JSONL transactions. After daemon death,
`session restore` rebuilds committed state from a checkpoint plus its journal
tail, or from complete new-format history if the checkpoint is missing/corrupt.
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

See [the durability contract](DURABILITY.md) for bounds, compatibility and tests.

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

#### Retry-safe mux requests

For a mutation whose response might be lost, use a durable envelope on the
**first attempt and every retry**:

```sh
id=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
base=$(yam session inspect --session work | awk -F= '$1 == "journal_next_sequence" {print $2}')
yam request "$id" "$base" pane split -v --session work

# Retry the identical command, ID and base after an uncertain response.
# Persist the envelope; do not regenerate it or refresh its base on retry.
yam request "$id" "$base" pane split -v --session work
```

The stored outcome is committed with the mutation and survives restart. Reusing
an ID for different data is rejected. The latest 256 receipts are retained;
expired envelopes are rejected rather than repeated. This supports pane
split/focus/close/resize and window create/focus/rename/close—not `send-keys`,
read-only commands, or terminal/process effects. Ordinary commands do not
implicitly acquire retry guarantees.

List/inspect commands emit bounded line-oriented records. Mutations that create
or select a target print its window and pane IDs. `pane send-keys` sends exact
stdin bytes (up to the control-frame limit); terminal input is not added to the
durable journal.

### Bindings

| Binding | Behavior |
| --- | --- |
| `Ctrl-a c` | Create and select a new one-pane window. |
| `Ctrl-a n` / `Ctrl-a p` | Select the next / previous open window. |
| `Ctrl-a ,`, then type a name and Return | Rename the active window. |
| `Ctrl-a w` | Open the current-session window picker. |
| `Ctrl-a ?` | Show session details and a bindings reference. |
| `Ctrl-a q` | Show temporary pane labels; type a label key to focus that pane. |
| `Ctrl-a v` | Split the focused pane top/bottom (`tmux split-window -v`). |
| `Ctrl-a s` | Split the focused pane left/right (`tmux split-window -h`). |
| `Ctrl-a h` / `Ctrl-a l` | Focus the nearest pane to the left / right. |
| `Ctrl-a j` / `Ctrl-a k` | Focus the nearest pane below / above. |
| `Ctrl-a H` / `Ctrl-a L` | Move the nearest vertical separator left / right by five cells. |
| `Ctrl-a J` / `Ctrl-a K` | Move the nearest horizontal separator down / up by five cells. |
| `Ctrl-a o` | Focus the next pane. |
| `Ctrl-a x` | Close the active pane and collapse its split. |
| `Ctrl-a [` | Enter copy mode for the focused pane. |
| `Ctrl-a ]` | Paste yam's most recently yanked selection into the focused pane. |
| `Ctrl-a d` | Exit yam and restore the outer terminal. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

#### Copy Mode

| Binding | Behavior |
| --- | --- |
| `h` / `j` / `k` / `l` | Move the logical cursor left / down / up / right. |
| `0` / `$` | Move to the start / end of the visible row. |
| `Ctrl-u` / `Ctrl-d` | Move up / down half a pane. |
| `g` / `G` | Move to the top / bottom of history. |
| `v` or Space | Begin a linear selection at the logical cursor. |
| `V` | Select the visible row. |
| `Ctrl-v` | Toggle rectangular selection. |
| `y` | Yank the active selection into yam's paste buffer. |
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

```ini
prefix = ctrl-a
# default-shell =
# default-command =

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
