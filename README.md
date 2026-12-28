<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art yam with green leaves">
</p>

# yam

yam (yet another multiplexer) is a terminal multiplexer with persistent sessions. It uses `libghostty` for terminal emulation and has built-in, experimental support for [Kitty graphics](ARCHITECTURE.md#kitty-image-presentation).

## Features

- **Agent activity** — See agent status at a glance in the sidebar and window picker via [OSC 7501](docs/usage.md#program-activity).
- **Durable sessions** — Automatic snapshots and a journal [restore your layout](ARCHITECTURE.md#durability-and-recovery) with fresh shells after a daemon crash.
- **Agent skills** — The [bundled skill](#agent-skills) lets Pi, Codex, and Claude Code run tasks in nearby panes without stealing focus.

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

yam ships a skill for agents to manage sessions and task delegation.

```sh
yam skills list
yam skills show
yam skills install pi            # also: codex or claude
yam skills install claude --project --dry-run
```

Add `--project` to install locally. See the [agent guide](docs/usage.md#coding-agents).

## Bindings

| Binding | Action |
| --- | --- |
| `Ctrl-a c` | Create a window. |
| `Ctrl-a n` / `Ctrl-a p` | Switch to the next / previous window. |
| `Ctrl-a t` / `Ctrl-a w` | Toggle the sidebar / open the searchable window picker. |
| `Ctrl-a v` / `Ctrl-a s` | Split top/bottom / left/right. |
| `Ctrl-a` then `h` / `j` / `k` / `l` | Focus a pane left / down / up / right. |
| `Ctrl-a [` | Enter copy mode. |
| `Ctrl-a =` | Open paste history. |
| `Ctrl-a Space` | Preview and choose a pane layout. |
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
