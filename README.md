<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art yam with green leaves">
</p>

# yam

yam (yet another multiplexer) is an experimental terminal multiplexer with persistent sessions, split panes, and a window sidebar leveraging libghostty for terminal emulation.

## Installation

Download the [latest release](https://github.com/cmpadden/yam/releases/latest) for macOS (Apple Silicon) or Linux (x86-64).

```sh
yam session create work  # start and attach
yam sessions list        # find your sessions
yam attach work          # reconnect after detaching
```

`Ctrl-a d` detaches and leaves your programs running. Use `yam --help` or `yam <command> --help` for CLI usage.

## Bindings

| Binding | Action |
| --- | --- |
| `Ctrl-a c` | Create a window. |
| `Ctrl-a n` / `Ctrl-a p` | Switch to the next / previous window. |
| `Ctrl-a t` / `Ctrl-a w` | Toggle the sidebar / open the searchable window picker. |
| `Ctrl-a v` / `Ctrl-a s` | Split top/bottom / left/right. |
| `Ctrl-a` then `h` / `j` / `k` / `l` | Focus a pane left / down / up / right. |
| `Ctrl-a [` | Enter copy mode. |
| `Ctrl-a ?` | Show session details and key hints. |

## Configuration

Run `yam config init` to create the default config at `$XDG_CONFIG_HOME/yam/config` (or `~/.config/yam/config`). For example:

```ini
prefix = ctrl-a
sidebar-width = 28
sidebar-format = #{window_index} #{window_name} [#{pane_count}]
terminal-title-format = #{session_name}: #{window_name}
```

## Additional resources

- [User guide](docs/usage.md)
- [Contributing and building](CONTRIBUTING.md)
- [Architecture and recovery](ARCHITECTURE.md)
