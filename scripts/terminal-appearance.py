"""Verify startup colors and a live theme change through an attached PTY."""
import fcntl
import os
from pathlib import Path
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time


yam = str(Path(sys.argv[1]).resolve())
light = b"eeee/eeee/eeee"
dark = b"2222/2222/2222"
queries = b"\x1b]10;?\x1b\\\x1b]11;?\x1b\\"

with tempfile.TemporaryDirectory(prefix="yam-theme-", dir="/tmp") as tmp:
    runtime = Path(tmp, "run")
    runtime.mkdir(mode=0o700)
    env = dict(os.environ, HOME=tmp, XDG_RUNTIME_DIR=str(runtime),
               XDG_CONFIG_HOME=str(Path(tmp, "config")), SHELL="/bin/sh",
               TERM="xterm-256color")
    env.pop("YAM_SESSION", None)
    config = Path(tmp, "config", "yam")
    config.mkdir(parents=True)
    startup_size = Path(tmp, "startup-size")
    (config / "config").write_text(f"default-command = stty size > '{startup_size}'; exec /bin/sh -i\n")
    ready = Path(tmp, "ready")
    done = Path(tmp, "done")
    worker = Path(tmp, "probe.py")
    worker.write_text(r"""
import os, select, sys, termios, tty
from pathlib import Path

ready, done = map(Path, sys.argv[1:])
old = termios.tcgetattr(0)

def read_until(suffix):
    data = b''
    while not data.endswith(suffix):
        assert select.select([0], [], [], 4)[0], data
        data += os.read(0, 256)
    return data

def query_bg():
    os.write(1, b'\x1b]11;?\x07')
    return read_until(b'\x07')

try:
    tty.setraw(0)
    response = query_bg()
    assert response == b'\x1b]11;rgb:eeee/eeee/eeee\x07', response
    os.write(1, b'\x1b[?996n')
    response = read_until(b'n')
    assert response == b'\x1b[?997;2n', response
    os.write(1, b'\x1b]10;?\x07')
    response = read_until(b'\x07')
    assert response == b'\x1b]10;rgb:2222/2222/2222\x07', response
    os.write(1, b'\x1b[?2031h')
    ready.touch()
    response = read_until(b'n')
    assert response == b'\x1b[?997;1n', response
    # The first query after the notification must already see the dark color.
    assert query_bg() == b'\x1b]11;rgb:2222/2222/2222\x07'
    done.touch()
finally:
    termios.tcsetattr(0, termios.TCSANOW, old)
""")

    master, slave = os.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 120, 0, 0))
    process = subprocess.Popen([yam, "session", "create", "theme-test"], env=env,
                               stdin=slave, stdout=slave, stderr=slave,
                               start_new_session=True)
    output = bytearray()

    def wait_for(predicate, *, during_exit=False):
        deadline = time.monotonic() + 8
        while not predicate():
            assert time.monotonic() < deadline and (during_exit or process.poll() is None), output[-600:]
            if select.select([master], [], [], 0.05)[0]:
                output.extend(os.read(master, 8192))

    def colors(foreground, background):
        os.write(master, b"\x1b]10;rgb:" + foreground + b"\x07"
                 + b"\x1b]11;rgb:" + background + b"\x1b\\")

    try:
        wait_for(lambda: queries in output)
        assert b"\x1b[?2031h\x1b[?996n" in output
        os.write(master, b"\x1b[?997;2n")
        colors(dark, light)
        wait_for(lambda: startup_size.exists() and startup_size.stat().st_size > 0)
        assert startup_size.read_text().strip() == "36 120"
        os.write(master, f"'{sys.executable}' '{worker}' '{ready}' '{done}'\r".encode())
        wait_for(ready.exists)
        os.write(master, b"\x1b[?997;1n")
        wait_for(lambda: output.count(queries) == 2)
        colors(light, dark)
        wait_for(done.exists)
        os.write(master, b"\x01d")
        wait_for(lambda: b"\x1b[?2031l" in output, during_exit=True)
        assert process.wait(timeout=5) == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=5)
        os.close(slave)
        os.close(master)
        subprocess.run([yam, "session", "delete", "theme-test"], env=env,
                       capture_output=True, timeout=10, check=False)

print("Terminal appearance startup, live update, and detach passed")
