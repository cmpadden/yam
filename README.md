<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art wicker basket of yams">
  <p align="center"><em>yam - yet another multiplexer</em></p>
</p>

# yam

`yam` is an experimental terminal multiplexer written in Zig composing PTY-backed panes using libghostty as the terminal-emulation engine.

## Build

Requires Zig 0.16.0 or newer:

```sh
just run
just build
just test
just install
```

### Sessions

```sh
# create default session
yam

# create named session
yam session create <name>

# Show: generated durable ID, window count, state, and human-readable snapshot time.
# State is attached, detached, or snapshotted (recoverable but not live).
yam sessions list

# attach, restore a snapshotted workspace (with fresh shells), or delete
yam session attach <name>
yam session restore <name-or-id>
yam session delete <name>

# view event log
yam events <name,id>
yam events --since 42 <name,id>
```

Events are retained under `~/.yam/sessions/<generated-id>/events.log`.

### Bindings

| Binding | Behavior |
| --- | --- |
| `Ctrl-a c` | Create and select a new one-pane window. |
| `Ctrl-a n` / `Ctrl-a p` | Select the next / previous open window. |
| `Ctrl-a ,`, then type a name and Return | Rename the active window. |
| `Ctrl-a w` | Open the current-session window picker. |
| `Ctrl-a ?` | Show session details and a bindings reference. |
| `Ctrl-a q` | Show temporary pane labels; type a label key to focus that pane. |
| Pane labels: Escape / other key | Cancel labels; other keys are sent to the previously focused pane. |
| Picker: text / Backspace | Filter named windows. |
| Picker: `Ctrl-n` / `Ctrl-p` | Move selection. |
| Picker: Return / Escape / `q` | Select / cancel. |
| `Ctrl-a v` | Split the focused pane top/bottom (`tmux split-window -v`). |
| `Ctrl-a s` | Split the focused pane left/right (`tmux split-window -h`). |
| `Ctrl-a h` / `Ctrl-a l` | Focus the nearest pane to the left / right. |
| `Ctrl-a j` / `Ctrl-a k` | Focus the nearest pane below / above. |
| `Ctrl-a H` / `Ctrl-a L` | Move the nearest vertical separator left / right by five cells. |
| `Ctrl-a J` / `Ctrl-a K` | Move the nearest horizontal separator down / up by five cells. |
| Resize repeat | `H`/`J`/`K`/`L` repeat without the prefix for 500 ms after a resize; holding Shift repeats naturally. |
| `Ctrl-a o` | Focus the next pane. |
| `Ctrl-a x` | Close the active pane and collapse its split. |
| `Ctrl-a [` | Enter copy mode for the focused pane. |
| `Ctrl-a ]` | Paste Yam's most recently yanked selection into the focused pane. |
| Copy mode: `h` / `j` / `k` / `l` | Move the logical cursor left / down / up / right. |
| Copy mode: `0` / `$` | Move to the start / end of the visible row. |
| Copy mode: `Ctrl-u` / `Ctrl-d` | Move up / down half a pane. |
| Copy mode: `g` / `G` | Move to the top / bottom of history. |
| Copy mode: `v` or Space | Begin a linear selection at the logical cursor. |
| Copy mode: `V` | Select the visible row. |
| Copy mode: `Ctrl-v` | Toggle rectangular selection. |
| Copy mode: `y` | Yank the active selection into Yam's paste buffer. |
| Copy mode: Escape | Clear the active selection and remain in copy mode. |
| Copy mode: `q` | Return to the live pane viewport without yanking. |
| `Ctrl-a d` | Exit yam and restore the outer terminal. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

### Configuration

Yam reads `$XDG_CONFIG_HOME/yam/config` (or `$HOME/.config/yam/config`).
Create the fully commented default file with `yam config init`; it never
overwrites an existing file. `yam config list` prints the current file.

```ini
prefix = ctrl-a
# default-shell =
# default-command =

# Prefix bindings may create a split pane with a command. These entries are
# repeatable; `cwd=` is optional and must be an absolute path.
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
