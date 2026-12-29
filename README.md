<p align="center">
  <img src="assets/yam-logo.png" width="160" height="160" alt="Pixel-art yam with green leaves">
</p>

# yam

yam (yet another multiplexer) is a terminal multiplexer with persistent sessions. It uses `libghostty` for terminal emulation and has built-in, experimental support for [Kitty graphics](ARCHITECTURE.md#kitty-image-presentation).

## Features

- **Agent activity** — See agent status in the sidebar and window picker via [OSC 7501](docs/usage.md#program-activity).
- **Durable sessions** — [Restore your layout](ARCHITECTURE.md#durability-and-recovery) with fresh shells after a daemon crash.
- **Terminal integration** — See focused-pane progress in Ghostty, use pane-local colors, and opt in to [command-completion notifications](docs/usage.md#command-completion-notifications) or [Kitty keyboard input](ARCHITECTURE.md#kitty-keyboard-input).
- **Agent skills** — [Run tasks in nearby panes or named worker windows](#agent-skills) without stealing focus.

## Installation

<!-- #region install -->

```sh
curl -fsSL https://raw.githubusercontent.com/cmpadden/yam/main/scripts/install.sh | sh
```

<!-- #endregion install -->

## Quick start

```sh
yam session create work  # start and attach
yam sessions list        # find your sessions
yam attach work          # reconnect after detaching
```

Use `yam --help` or `yam <command> --help` for CLI usage.

## Agent skills

yam ships a skill for agents to delegate work to named windows in the same session and check their results.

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
| `Ctrl-a d` | Detach and leave the session running. |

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
- [Building and contributing](CONTRIBUTING.md)
- [Ghostty and SSH smoke checks](docs/terminal-smoke.md)
- [Architecture and recovery](ARCHITECTURE.md)
