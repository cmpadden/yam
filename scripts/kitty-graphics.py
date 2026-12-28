"""PTY/daemon Kitty smoke: multipart RGBA by default, or a real icat PNG upload."""
import base64
import fcntl
import os
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

if len(sys.argv) not in (2, 3):
    sys.exit(f"usage: {sys.argv[0]} PATH_TO_YAM [PATH_TO_KITTEN]")
yam = str(Path(sys.argv[1]).resolve())
kitten = str(Path(sys.argv[2]).resolve()) if len(sys.argv) == 3 else None
color = b"\x00\xff\x00\xff" if kitten else b"\x12\x34\x56\xff"
width, height = (1, 1) if kitten else (192, 120)
pixels = color * (width * height)
sequence = re.compile(rb"\x1b_G([^;\x1b]*);([^\x1b]*)\x1b\\")


def image_from(stream):
    parts = []
    for command in sequence.finditer(stream):
        fields = dict(field.split(b"=") for field in command[1].split(b","))
        if fields.get(b"a") == b"T":
            assert fields[b"i"] != b"7", "pane image ID leaked to outer terminal"
            assert fields[b"f"] == b"32", "yam did not encode the image as RGBA"
            assert fields[b"s"] == str(width).encode() and fields[b"v"] == str(height).encode()
            parts = [command[2]]
        elif parts and fields.get(b"m") is not None:
            parts.append(command[2])
        else:
            continue
        if fields[b"m"] == b"0":
            assert (len(parts) > 1) == (kitten is None)
            return base64.b64decode(b"".join(parts), validate=True)
    return None


def wait_for(master, process, capture, predicate):
    deadline = time.monotonic() + 15
    while not predicate():
        if time.monotonic() >= deadline or process.poll() is not None:
            raise AssertionError(f"no expected terminal output (exit {process.poll()}): {capture[-500:]!r}")
        if select.select([master], [], [], 0.05)[0]:
            capture.extend(os.read(master, 8192))


with tempfile.TemporaryDirectory(prefix="yam-kg-", dir="/tmp") as tmp:
    runtime = Path(tmp, "run")
    runtime.mkdir(mode=0o700)
    env = dict(os.environ, HOME=tmp, XDG_RUNTIME_DIR=str(runtime),
               XDG_CONFIG_HOME=str(Path(tmp, "config")), SHELL="/bin/sh",
               TERM="xterm-kitty")
    env.pop("YAM_SESSION", None)
    env.pop("YAM_KITTY_GRAPHICS", None)
    env.pop("TERM_PROGRAM", None)
    icat_command = None
    if kitten:
        fixture = Path(tmp, "green.png")
        fixture.write_bytes(base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNg+M/wHwAEAQH/cetH5QAAAABJRU5ErkJggg=="
        ))
        icat_command = [kitten, "icat", "--transfer-mode=stream", "--engine=builtin",
                        "--stdin=no", "--passthrough=none", "--place=2x1@1x1", "--image-id=7", str(fixture)]
    status = Path(tmp, "status")
    program = Path(tmp, "send.py")
    program.write_text(f"""
import base64, os, select, subprocess, sys, termios, tty
from pathlib import Path
with open('/dev/tty', 'r+b', buffering=0) as streams:
    fd = streams.fileno()
    old = termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        os.write(fd, b'\\x1b_Ga=q,f=24,i=7,s=1,v=1;AAAA\\x1b\\\\')
        response = b''
        while not response.endswith(b'\\x1b\\\\'):
            assert select.select([fd], [], [], 3)[0], 'no Kitty query reply'
            response += os.read(fd, 128)
        assert response == b'\\x1b_Gi=7;OK\\x1b\\\\', response
        icat_command = {icat_command!r}
        if icat_command is not None:
            subprocess.run(icat_command, timeout=5, check=True)
        else:
            data = base64.b64encode({color!r} * ({width} * {height}))
            sys.stdout.buffer.write(b'\\x1b[2;2H')
            for start in range(0, len(data), 4096):
                end = min(start + 4096, len(data))
                keys = b'a=T,f=32,C=1,q=2,i=7,s={width},v={height},' if start == 0 else b''
                sys.stdout.buffer.write(b'\\x1b_G' + keys + b'm=%d;' % (end < len(data)) + data[start:end] + b'\\x1b\\\\')
            sys.stdout.buffer.flush()
        Path({str(status)!r}).touch()
    finally:
        termios.tcsetattr(fd, termios.TCSANOW, old)
""")

    def interact(arguments, launch):
        master, slave = os.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 640, 384))
        original = termios.tcgetattr(slave)
        proc = subprocess.Popen([yam, *arguments], env=env, stdin=slave, stdout=slave,
                                stderr=slave, start_new_session=True)
        output = bytearray()
        try:
            wait_for(master, proc, output, lambda: b"\x1b[?1049h" in output)
            if launch:
                os.write(master, f"'{sys.executable}' '{program}'\n".encode())
                if not kitten:
                    # Let the outer TTY apply backpressure during the large upload.
                    limit = time.monotonic() + 5
                    while not status.exists() and proc.poll() is None and time.monotonic() < limit:
                        time.sleep(0.01)
            wait_for(master, proc, output, lambda: (not launch or status.exists()) and image_from(output) is not None)
            assert image_from(output) == pixels
            assert b"\x1b_Gi=7;OK" not in output, "pane query reply reached outer terminal"
            if launch:
                # Change only the pixels on an idle client. This PTY is not its
                # controlling terminal, so deliver SIGWINCH explicitly.
                before = len(output)
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 720, 432))
                os.kill(proc.pid, signal.SIGWINCH)
                wait_for(master, proc, output, lambda: image_from(output[before:]) is not None)
                assert image_from(output[before:]) == pixels
            detach_start = len(output)
            os.write(master, b"\x01d")
            deadline = time.monotonic() + 5
            while b"\x1b[?1049l" not in output[detach_start:]:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                    raise AssertionError("terminal did not restore on detach")
                output.extend(os.read(master, 8192))
            assert proc.wait(timeout=5) == 0
            assert termios.tcgetattr(slave)[3] == original[3]
            detach = output[detach_start:]
            assert detach.index(b"\x1b_Ga=d,d=I") < detach.index(b"\x1b[?1049l")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            os.close(slave)
            os.close(master)

    try:
        interact(["session", "create", "graphics-test"], launch=True)
        env.update(TERM="xterm-256color", TERM_PROGRAM="ghostty")
        interact(["attach", "graphics-test"], launch=False)
    finally:
        deleted = subprocess.run([yam, "session", "delete", "graphics-test"], env=env,
                                 capture_output=True, timeout=10)
    assert deleted.returncode == 0, deleted.stderr

upload = "kitten icat stream PNG" if kitten else "multipart presentation and backpressure"
print(f"Kitty/Ghostty auto-detection, Kitty query, {upload}, idle pixel resize, cleanup, and reattach passed")
