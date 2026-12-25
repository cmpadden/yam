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

Pi and Codex share `~/.agents/skills/`; Claude Code uses `~/.claude/skills/`
(or `$CLAUDE_CONFIG_DIR/skills/`). `--project` installs under the current
directory instead. The installer doesn't overwrite existing skills, install
hooks, or change harness settings. See [the workflow](docs/usage.md#coding-agents).

## Architecture

<p align="center">
  <img src="assets/yam-live-session.svg" width="720" alt="Input travels from the attached client over a Unix socket to the daemon and through a PTY to the pane process. The daemon emulates pane output with libghostty and sends the composed display back.">
</p>

Detach and reconnect to the same shells. If the daemon crashes, [recovery](ARCHITECTURE.md#durability-and-recovery) restores the session layout and starts fresh shells.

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
