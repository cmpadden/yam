"""Headless terminal-keys smoke: synthetic input, not a Ghostty test."""
import fcntl
import os
from pathlib import Path
import select
import shlex
import struct
import subprocess
import sys
import tempfile
import termios
import time

if len(sys.argv) != 2:
    sys.exit(f"usage: {sys.argv[0]} PATH_TO_YAM")
yam = str(Path(sys.argv[1]).resolve())
probe = Path(__file__).resolve().with_name("terminal-keys.py")
query, push, pop = b"\x1b[?u", b"\x1b[>1u", b"\x1b[<1u"
alt_on, alt_off = b"\x1b[?1049h", b"\x1b[?1049l"
csi_keys = [b"\x1b[105;5u", b"\t", b"\x1b[13;2u", b"\r"]
legacy_keys = [b"\t", b"\t", b"\r", b"\r"]
labels = [b"Ctrl-I", b"Tab", b"Shift-Enter", b"Enter"]


def interact(args, env, *, answer):
    master, slave = os.openpty()
    process = None
    output = bytearray()

    def read_until(marker=None, timeout=5):
        deadline = time.monotonic() + timeout
        while marker is None or marker not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                assert marker is None, (marker, output[-800:])
                return
            data = os.read(master, 8192)
            assert data and len(output) < 1_000_000, (marker, output[-800:])
            output.extend(data)

    try:
        original = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        process = subprocess.Popen([yam, *args], env=env, stdin=slave, stdout=slave,
                                   stderr=slave, start_new_session=True)
        read_until(alt_on)
        if answer is None:  # Opt-in disabled.
            read_until(timeout=0.3)
            assert query not in output
        else:
            read_until(query)
            assert output.index(alt_on) < output.index(query) and push not in output
            if answer:
                os.write(master, b"\x1b[?0u")
                read_until(push)
            else:
                read_until(timeout=3.2)  # Simulate ignoring the 3-second probe.
            assert (push in output) == answer

        for legacy in ([False, True] if answer else [answer is None]):
            command = shlex.join([sys.executable, str(probe)] + (["--legacy"] if legacy else []))
            output.clear()
            os.write(master, (r"printf '\033[2J\033[H'; " + command + "\r").encode())
            sent_keys = csi_keys if answer is not False else legacy_keys
            expected_keys = legacy_keys if answer and legacy else sent_keys
            for label, key, expected in zip(labels, sent_keys, expected_keys):
                prompt = b"Press " + label + b":"
                read_until(prompt)
                output.clear()
                os.write(master, key)
                read_until(b"bytes: " + expected.hex(" ").encode())

        output.clear()
        os.write(master, b"\x01d")
        read_until(alt_off)
        assert process.wait(timeout=5) == 0
        assert termios.tcgetattr(slave) == original
        if answer:
            assert output.index(pop) < output.index(alt_off)
        else:
            assert push not in output and pop not in output
    finally:
        if process is not None and process.poll() is None:
            process.kill()
            process.wait(timeout=5)
        os.close(slave)
        os.close(master)


with tempfile.TemporaryDirectory(prefix="yam-keys-", dir="/tmp") as tmp:
    env = dict(os.environ, HOME=tmp, XDG_RUNTIME_DIR=tmp, XDG_CONFIG_HOME=tmp,
               SHELL="/bin/sh", TERM="xterm-256color", YAM_KITTY_KEYS="1", YAM_KITTY_GRAPHICS="0")
    for name in ("ENV", "BASH_ENV", "YAM_SESSION", "YAM_PANE", "TERM_PROGRAM"):
        env.pop(name, None)
    try:
        interact(["session", "create", "smoke"], env, answer=True)
        interact(["attach", "smoke"], env, answer=False)
        env.pop("YAM_KITTY_KEYS")
        interact(["attach", "smoke"], env, answer=None)
    finally:
        deleted = subprocess.run([yam, "session", "delete", "smoke"], env=env,
                                 capture_output=True, timeout=10)
    assert deleted.returncode == 0, deleted.stderr

print("Kitty negotiation, opted-in/legacy pane input, unanswered and no-opt-in fallback, and detach cleanup passed")
