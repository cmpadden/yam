<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art yam with green leaves">
</p>

# yam

yam (yet another multiplexer) is a terminal multiplexer with persistent sessions. It uses `libghostty` for terminal emulation and has built-in, experimental support for [Kitty graphics](ARCHITECTURE.md#kitty-image-presentation).

## Installation

```sh
curl -fsSL https://raw.githubusercontent.com/cmpadden/yam/main/scripts/install.sh | sh
```

## Quick start

```sh
yam session create work  # start and attach
yam sessions list        # find your sessions
yam attach work          # reconnect after detaching
```

Use `yam --help` or `yam <command> --help` for CLI usage.

## Agent skills

yam ships a skill for running commands in a visible split without stealing
focus, waiting for the real exit result, and reading pane output.

```sh
yam skills list
yam skills show
yam skills install pi            # also: codex or claude
yam skills install claude --project --dry-run
```

Add `--project` to install locally. See the [agent guide](docs/usage.md#coding-agents).

## Architecture

<p align="center">
  <img src="assets/yam-pane-fanout.svg" width="720" alt="One terminal attaches to a yam session. Window 1 contains two panes; Window 2 contains one. Today, if yam runs in a sandbox, its pane shells share that sandbox. A possible future design gives each pane its own sandbox while keeping a single session daemon.">
</p>

Each pane has its own process, but yam doesn’t provision per-pane sandboxes.
The right side shows a possible future design, not a feature available today.

[Attach locally or over SSH](ARCHITECTURE.md#attaching-locally-or-over-ssh).
Detaching leaves the shells running. If the daemon crashes,
[recovery](ARCHITECTURE.md#durability-and-recovery) restores the session layout
and starts fresh shells.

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
