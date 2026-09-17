<p align="center">
  <img src="assets/wicker-basket-yams-pixel.jpg" width="160" height="160" alt="Pixel-art wicker basket of yams">
  <p align="center"><em>yam - yet another multiplexer</em></p>
</p>

# yam

`yam` is an experimental terminal multiplexer written in Zig composing PTY-backed panes using libghostty as the terminal-emulation engine.

## Build

Requires Zig 0.16.0 or newer:

```sh
zig build
zig build run
```

Run `zig build run` from a real terminal (not redirected or piped). Yam starts one interactive `$SHELL` in a full-screen pane.

### Sessions

```sh
# create default session
yam

# create named session
yam session create <name>

# Show: name, generated durable ID, window count, and attachment state.
yam sessions list

# attach or delete a session
yam session attach <name>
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
| Picker: text / Backspace | Filter named windows. |
| Picker: `Ctrl-n` / `Ctrl-p` | Move selection. |
| Picker: Return / Escape / `q` | Select / cancel. |
| `Ctrl-a v` | Split the focused pane top/bottom (`tmux split-window -v`). |
| `Ctrl-a s` | Split the focused pane left/right (`tmux split-window -h`). |
| `Ctrl-a h` / `Ctrl-a l` | Focus the nearest pane to the left / right. |
| `Ctrl-a j` / `Ctrl-a k` | Focus the nearest pane below / above. |
| `Ctrl-a o` | Focus the next pane. |
| `Ctrl-a x` | Close the active pane and collapse its split. |
| `Ctrl-a [` | Enter scroll mode for the focused pane. |
| Scroll mode: `Ctrl-u` / `Ctrl-d` | Scroll up / down half a pane. |
| Scroll mode: `k` / `j` | Scroll up / down one row. |
| Scroll mode: `q`, Escape, or Return | Return to the live pane viewport. |
| `Ctrl-a d` | Exit yam and restore the outer terminal. |
| `Ctrl-a Ctrl-a` | Send literal `Ctrl-a` to the focused pane. |

### Configuration

```ini
# `$XDG_CONFIG_HOME/yam/config`

prefix = ctrl-a
pane-border = colour238
pane-active-border = colour238
```
