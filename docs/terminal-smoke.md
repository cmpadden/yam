# Real-terminal smoke checks

Use a fresh Ghostty surface outside any multiplexer. Use default keybindings,
turn off Ghostty shell integration for this run, and allow Ghostty desktop
notifications in the OS (no Do Not Disturb). To ignore personal Ghostty config,
launch with `--config-default-files=false --shell-integration=none
--desktop-notifications=true` (on macOS, pass flags via `open -na Ghostty.app
--args`). Start a disposable Bash with `bash --noprofile --norc -i`.

## Disposable setup

From the checkout in that shell, with Python 3 and `kitten` on `PATH`:

```sh
nix develop -c zig build
export SMOKE_PROBE="$PWD/scripts/terminal-keys.py"
yam_bin="$PWD/zig-out/bin/yam"
```

Run this setup block once per test shell; keep using that same outer shell
for all attachments. The config and session are private to this run.

```sh
test -x "$yam_bin" || exit 1
SMOKE_DIR=$(mktemp -d /tmp/yam-smoke.XXXXXXXX) || exit 1
export SMOKE_DIR XDG_RUNTIME_DIR="$SMOKE_DIR/run" XDG_CONFIG_HOME="$SMOKE_DIR/config"
export INPUTRC=/dev/null
unset YAM_SESSION YAM_PANE YAM_KITTY_KEYS YAM_KITTY_GRAPHICS ENV BASH_ENV
trap '"$yam_bin" session delete smoke 2>/dev/null || :; rm -rf -- "$SMOKE_DIR"' EXIT
mkdir -m 700 "$XDG_RUNTIME_DIR" && mkdir -p "$XDG_CONFIG_HOME/yam" || exit 1
touch "$SMOKE_DIR/yam-completion-target"
cat > "$XDG_CONFIG_HOME/yam/config" <<'EOF'
default-shell = /bin/bash
default-command = exec /bin/bash --noprofile --norc -i
command-notify-min-duration-ms = 4000
command-notify-failures-only = true
EOF
```

Prefix bindings below are two presses: press/release `Ctrl-a`, then the next
key. When finished, detach (`Ctrl-a d`), run `"$yam_bin" session delete smoke`
from the outer shell, then `exit` to remove the scratch directory. The exit
trap also tries to delete the session if you skip explicit deletion.

## Keyboard: opt-in, pane fallback, detach

1. **Outside yam**, run `"$SMOKE_PROBE" --flags` and record the raw reply
   (usually `1b 5b 3f 30 75`, `CSI ? 0 u`). Run `"$SMOKE_PROBE" --legacy` to
   record the four unmodified-mode inputs as a baseline. For every key probe,
   press the named **physical key** once at each prompt; don't paste escapes
   or use `send-keys`. The probe exits after four presses or 30 seconds;
   `Ctrl-c` cancels it.
2. Start `YAM_KITTY_KEYS=1 "$yam_bin" session create smoke`. In the pane, run
   `"$SMOKE_PROBE"`. It pushes only Kitty flag 1 in the pane. Expect:

   | Press | Pane bytes (hex) |
   | --- | --- |
   | Ctrl-I | `1b 5b 31 30 35 3b 35 75` |
   | Tab | `09` |
   | Shift-Enter | `1b 5b 31 33 3b 32 75` |
   | Enter | `0d` |

3. In the same pane, `"$SMOKE_PROBE" --legacy` should instead show `09`, `09`,
   `0d`, `0d`, in that order. Back at the plain Bash prompt, `cd "$SMOKE_DIR"`.
   Type (don't submit) `printf '%s\n' yam-comp` and press Tab: it should complete
   to `yam-completion-target`. Clear the line with `Ctrl-u` and try again with
   Ctrl-I: same completion. Press Shift-Enter to execute the completed line.
4. Detach with `Ctrl-a d`. The outer prompt should echo and edit normally.
   Run `"$SMOKE_PROBE" --flags` again **outside yam**: the reply must match the
   pre-attach reply. A query from inside yam only reads pane flags and cannot
   prove outer cleanup.
5. **No opt-in control:** attach with `"$yam_bin" attach smoke` (no env
   override). The pane's `--legacy` readings should now match your direct
   `--legacy` baseline; ordinary Tab completion and Enter must still work.
   Don't assume every terminal sends legacy aliases: Ghostty can send a
   fixterms Ctrl-I sequence even without flag 1. For a separate **unsupported
   outer terminal** test, use a terminal whose direct `--flags` gets no reply
   and attach with `YAM_KITTY_KEYS=1`. Wait at least four seconds; check normal
   Tab completion, Enter, and detach (no visible query debris or stuck mode).
   The headless test below also checks the unanswered-query path on the wire.

## Native command completion: OSC 133

Keep a client attached. At its Bash prompt, define a deterministic stand-in
for shell hooks so the smoke does not depend on a user's prompt setup:

```sh
marked() {
    printf '\033]133;C\007'
    "$@"
    status=$?
    printf '\033]133;D;%s\007' "$status"
    return "$status"
}
```

Run one case at a time and allow a few seconds for delivery before starting
the next one. Blur means switching to **another app** while leaving Ghostty
open, not merely picking a different yam window or pane.

| Command in pane | At completion | Expect native alert |
| --- | --- | --- |
| `marked sh -c 'sleep 6; exit 7'` | Keep Ghostty focused | No |
| `marked sleep 6` | Blur immediately, wait past completion | No (exit 0) |
| `marked sh -c 'sleep 3; exit 7'` | Blur immediately, wait past completion | No (under 4 seconds) |
| `marked sh -c 'sleep 6; exit 7'` | Blur immediately, wait past completion | Yes: `yam: Command finished`, window/pane IDs, time and exit 7, not the command line |
| `marked sh -c 'sleep 6; exit 7'` | Detach immediately, wait past completion, then reattach and blur | No; also not replayed on reattach |

Unknown outer focus is treated as focused. Unknown exit status (a `D` mark
without status) is suppressed in failures-only mode. If the positive case
fails, detach and try `sleep 4; printf '\033]777;notify;Smoke;Direct Ghostty check\007'`
in Ghostty itself, switching away during the sleep. A missing direct alert
indicates a terminal/OS delivery problem, not evidence about yam gating.

## Static `icat`: local and SSH

In a fresh yam window (`Ctrl-a c`), render a small two-color PNG using explicit
inline streaming (not file/shared memory, tmux passthrough or animation):

```sh
python3 - <<'PY'
import base64, os, subprocess
from pathlib import Path
png = Path(os.environ['SMOKE_DIR'], 'blocks.png')
png.write_bytes(base64.b64decode(
    'iVBORw0KGgoAAAANSUhEUgAAAGAAAAAwCAIAAABhdOiYAAAAcUlEQVR4nO3QAQ2AMAAEsUlHIJ6GjD+SJlXQc9+Tcp7bMh8RJEiQoJD9iCBBggSFzEcECRIkKGQ/IkiQIEEh8xFBggQJCtmPCBIkSFDIfESQIEGCQvYjggQJEhQyHxEkSJCgkP2IIEGCBIXMRwT9O+gDEnybtPIb80EAAAAASUVORK5CYII='
))
subprocess.run(['kitten', 'icat', '--transfer-mode=stream', '--engine=builtin',
                '--stdin=no', '--passthrough=none', '--place=12x5@2x4',
                str(png)], check=True, timeout=10)
print('\033[12;1H', end='')  # Leave the next shell prompt below the image.
PY
```

Expect yellow and blue blocks near the top left. Resize Ghostty wider and
narrower (keep at least 60 columns and 20 rows). Switch away and back with
`Ctrl-a p` / `Ctrl-a n`: no image in the other window; one correctly positioned
image when you return. Detach: no image at the outer prompt. Reattach with
`"$yam_bin" attach smoke`: the image should redraw without rerunning `icat`.
Keep the daemon alive; this is reattachment, not crash recovery. If local
auto-detection fails, use the same geometry overrides described below.

Repeat the graphics check as **Ghostty → SSH PTY → remote yam → remote
`kitten icat`**. Detach or finish the local run first. Use only an approved host
with its host key already trusted, Bash, Python 3, `yam` and `kitten` installed;
set `SMOKE_HOST` to its `user@host`, not a private SSH alias. Use `exit` to
end the run, or `~.` on a fresh line to quit a stuck SSH client:

```sh
ssh -F /dev/null -o StrictHostKeyChecking=yes -o ConnectTimeout=5 \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -tt -- "$SMOKE_HOST" \
    'exec /bin/bash --noprofile --norc -i'
```

On the remote shell, set `yam_bin=$(command -v yam)`, run the disposable setup
block, and run `"$yam_bin" session create smoke` to start. Create the second
window and repeat the image, resize, switch, detach and reattach checks in the
same SSH connection. First try auto-detection. If SSH loses the terminal
identity, use `YAM_KITTY_GRAPHICS=1` on create/attach; if the remote PTY also
lacks pixel dimensions, use `YAM_KITTY_GRAPHICS=<width>x<height>` with the actual
Ghostty cell size in pixels on each attach. Record which case worked rather
than calling the override an auto-detection pass. Delete the remote session
and `exit` as above; the cleanup runs on the remote side.

## Verification status

Run from the repo after building (the second command uses the installed
`kitten`):

```sh
nix develop -c python3 scripts/terminal-keys-pty.py zig-out/bin/yam
nix develop -c python3 scripts/kitty-graphics.py zig-out/bin/yam "$(command -v kitten)"
```

Verified locally: synthetic PTY Kitty negotiation, opted-in and legacy pane
bytes, unanswered and no-opt-in fallback, detach pop/TTY restoration; real
`kitten icat` PNG upload through yam to a PTY, including idle pixel resize and
reattach.
These are not GUI tests. Physical Ghostty keystrokes, shell completion, native
notifications, visible image resize/switch/reattach and the SSH route are
pending. Ghostty was installed but not running, and no SSH host was approved.
