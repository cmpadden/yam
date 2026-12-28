"""Exercise the real attach client against isolated socket peers and live daemons."""
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import select
import shlex
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time


yam = str(Path(sys.argv[1]).resolve())
version = subprocess.check_output([yam, "--version"], text=True).strip().split(maxsplit=1)[1]
header = struct.Struct("<BBI")
maximum = 64 * 1024


def frame(tag, payload=b""):
    return header.pack(tag, 0, len(payload)) + payload


def receive(peer):
    def read(length):
        data = bytearray()
        while len(data) < length:
            part = peer.recv(length - len(data))
            assert part, "client closed the socket"
            data.extend(part)
        return bytes(data)

    tag, reserved, length = header.unpack(read(header.size))
    assert reserved == 0 and length <= maximum
    return tag, read(length)


def resize(tty, columns):
    fcntl.ioctl(tty, termios.TIOCSWINSZ, struct.pack("HHHH", 24, columns, 0, 0))


@contextmanager
def attachment(legacy_kitty=False):
    with tempfile.TemporaryDirectory(prefix="yam-bp-", dir="/tmp") as home:
        root = Path(home, "yam")
        root.mkdir(mode=0o700)
        session = "01a058a8-95d5-71eb-8b22-b41075c18284"
        metadata = root / f"{session}.meta"
        metadata.write_text(f"version=1\nid={session}\nname=test\npid={os.getpid()}\n"
                            f"created_unix_seconds=1\nwindow_count=1\nattached=0\nbackend_version={version}\n")
        metadata.chmod(0o600)
        master, slave = os.openpty()
        rd, wr = os.pipe()
        resize(slave, 80)
        saved = termios.tcgetattr(slave)
        env = dict(os.environ, HOME=home, XDG_RUNTIME_DIR=home,
                   YAM_KITTY_KEYS="1" if legacy_kitty else "0",
                   YAM_KITTY_GRAPHICS="0", TERM="xterm-256color")
        env.pop("YAM_SESSION", None)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(root / f"s-{session}.sock"))
            listener.listen()
            listener.settimeout(5)
            client = subprocess.Popen([yam, "attach", session], env=env, stdin=slave, stdout=wr,
                                      stderr=subprocess.PIPE, start_new_session=True)
            try:
                probe, _ = listener.accept()
                with probe:
                    probe.settimeout(5)
                    assert receive(probe) == (5, b"")
                    probe.sendall(frame(7))
                if legacy_kitty:
                    rejected, _ = listener.accept()
                    with rejected:
                        rejected.settimeout(5)
                        assert receive(rejected)[0] == 17
                        rejected.sendall(frame(8))
                peer, _ = listener.accept()
                with peer:
                    peer.settimeout(5)
                    assert receive(peer)[0] == (15 if legacy_kitty else 1)
                    peer.sendall(frame(7))
                    setup = bytearray()
                    while b"\x1b[?1004h" not in setup:
                        assert select.select([rd], [], [], 5)[0], setup
                        setup.extend(os.read(rd, 4096))
                    assert termios.tcgetattr(slave) != saved
                    yield client, peer, master, slave, rd, wr
                    restored = termios.tcgetattr(slave)
                    assert restored == saved, (restored, saved)
            finally:
                if client.poll() is None:
                    client.kill()
                client.wait(timeout=5)
                client.stderr.close()
                for fd in (master, slave, rd, wr):
                    os.close(fd)


def fill_pipe(wr):
    was_blocking = os.get_blocking(wr)
    os.set_blocking(wr, False)
    for chunk in (b"A" * 4096, b"A"):
        try:
            while True:
                os.write(wr, chunk)
        except BlockingIOError:
            pass
    os.set_blocking(wr, was_blocking)


def detached_output():
    with attachment() as (client, peer, _, _, _, wr):
        # Fill the pipe after startup and never drain it. The second frame will
        # not fit into staging, even if poll happened to notice the first.
        fill_pipe(wr)
        peer.sendall(frame(9, b"B" * maximum) + frame(9, b"C" * maximum))
        peer.close()
        assert client.wait(timeout=2) == 0, client.stderr.read()


def resize_storm():
    with attachment() as (client, peer, master, slave, _, _):
        # Saturate the forward socket, client FrameQueue, and PTY input while
        # the peer deliberately reads nothing. Track every accepted PTY byte.
        paste = bytearray(b"\x1b[200~")
        os.write(master, paste)
        os.set_blocking(master, False)
        deadline = time.monotonic() + 5
        while select.select([], [master], [], .15)[1]:
            assert time.monotonic() < deadline, "couldn't saturate PTY input"
            chunk = bytes([65 + len(paste) % 26]) * 4096
            try:
                paste.extend(chunk[:os.write(master, chunk)])
            except BlockingIOError:
                continue
        # Explicit signals also exercise same-geometry invalidation when the
        # terminal ends the drag at the original size.
        for i in range(680):
            resize(slave, 81 if i % 2 == 0 else 80)
            client.send_signal(signal.SIGWINCH)
            time.sleep(.002)
            assert client.poll() is None, client.stderr.read()
        positions = []
        observed = bytearray()
        ended = False
        while len(observed) < len(paste) or not ended or not positions:
            if not ended:
                try:
                    end = b"\x1b[201~"
                    wrote = os.write(master, end)
                    assert wrote == len(end)
                    paste.extend(end)
                    ended = True
                except BlockingIOError:
                    pass
            tag, payload = receive(peer)
            if tag == 2:
                observed.extend(payload)
            else:
                assert tag == 3, tag
                positions.append((len(observed), struct.unpack("<HHHH", payload)))
        assert observed == paste
        # At least a frame queue of input was ordered before the resize;
        # the newest geometry is sent once, even though it equals the attach.
        assert len(positions) == 1 and positions[0][0] >= maximum - 4096, positions
        assert positions[0][1] == (80, 24, 0, 0), positions
        peer.close()
        assert client.wait(timeout=2) == 0, client.stderr.read()


def kitty_probe(stall_output):
    with tempfile.TemporaryDirectory(prefix="yam-keys-", dir="/tmp") as home:
        config = Path(home, "config", "yam")
        config.mkdir(parents=True)
        ready, observed = Path(home, "ready"), Path(home, "observed")
        worker = Path(home, "keys.py")
        worker.write_text("""import os, sys, tty
from pathlib import Path
tty.setraw(0)
Path(sys.argv[1]).touch()
with open(sys.argv[2], 'ab', buffering=0) as out:
    while True:
        out.write(os.read(0, 4096))
""")
        (config / "config").write_text(
            f"default-command = exec '{sys.executable}' '{worker}' '{ready}' '{observed}'\n"
        )
        env = dict(os.environ, HOME=home, XDG_RUNTIME_DIR=home, XDG_CONFIG_HOME=str(config.parent),
                   SHELL="/bin/sh", TERM="xterm-256color", YAM_KITTY_KEYS="1", YAM_KITTY_GRAPHICS="0")
        env.pop("YAM_SESSION", None)
        master, slave = os.openpty()
        resize(slave, 80)
        rd, wr = os.pipe()
        if stall_output:
            fill_pipe(wr)
        client = subprocess.Popen([yam, "session", "create", "keys"], env=env, stdin=slave, stdout=wr,
                                  stderr=subprocess.PIPE, start_new_session=True)
        output = bytearray()

        def wait_for(predicate):
            deadline = time.monotonic() + 5
            while not predicate():
                assert deadline > time.monotonic() and client.poll() is None, output[-350:]
                if select.select([rd], [], [], .05)[0]:
                    output.extend(os.read(rd, 8192))

        try:
            if stall_output:
                # The live daemon has already started the pane and queued the
                # probe; it cannot possibly have been written to the full pipe.
                deadline = time.monotonic() + 1
                while not ready.exists():
                    assert time.monotonic() < deadline, "pane hasn't started"
                    time.sleep(.01)
                time.sleep(3.2)
            wait_for(lambda: ready.exists() and b"\x1b[?u" in output)
            if not stall_output:
                # Here output completed promptly, but the terminal responds
                # only after negotiation's actual reply deadline.
                time.sleep(3.2)
            os.write(master, b"\x1b[?0uOK")
            wait_for(lambda: observed.exists() and b"OK" in observed.read_bytes())
            assert observed.read_bytes() == b"OK", observed.read_bytes()
            if stall_output:
                wait_for(lambda: b"\x1b[>1u" in output)
            os.write(master, b"\x01d")
            assert client.wait(timeout=2) == 0, client.stderr.read()
            if not stall_output:
                while select.select([rd], [], [], 0)[0]:
                    output.extend(os.read(rd, 8192))
                assert b"\x1b[>1u" not in output, "late reply activated Kitty mode"
        finally:
            if client.poll() is None:
                client.kill()
            client.wait(timeout=5)
            client.stderr.close()
            for fd in (master, slave, rd, wr):
                os.close(fd)
            subprocess.run([yam, "session", "delete", "keys"], env=env, capture_output=True, timeout=5)


def legacy_kitty():
    with attachment(legacy_kitty=True) as (client, peer, master, _, rd, _):
        output = bytearray()

        def wait_output(suffix):
            while suffix not in output:
                assert select.select([rd], [], [], 2)[0], output
                output.extend(os.read(rd, 4096))

        peer.sendall(frame(9, b"\x1b[?u"))
        wait_output(b"\x1b[?u")
        os.write(master, b"\x1b[?0u")
        reply = bytearray()
        while len(reply) < len(b"\x1b[?0u"):
            tag, payload = receive(peer)
            assert tag == 2, "unexpected confirmation to a legacy daemon"
            reply.extend(payload)
        assert reply == b"\x1b[?0u"

        # Exercise the normal drain too: the legacy push and final output
        # must appear in order, before the keyboard pop in client cleanup.
        peer.sendall(frame(9, b"before") + frame(16) + frame(9, b"after"))
        peer.close()
        wait_output(b"\x1b[<1u")
        assert b"before\x1b[>1uafter\x1b[<1u" in output, output
        assert client.wait(timeout=2) == 0, client.stderr.read()


def paste_resize_focus():
    with tempfile.TemporaryDirectory(prefix="yam-paste-", dir="/tmp") as home:
        root = Path(home)
        runtime, config = root / "run", root / "config" / "yam"
        runtime.mkdir(mode=0o700)
        config.mkdir(parents=True)
        env = dict(os.environ, HOME=home, XDG_RUNTIME_DIR=str(runtime),
                   XDG_CONFIG_HOME=str(config.parent), SHELL="/bin/sh",
                   TERM="xterm-256color", YAM_KITTY_KEYS="0", YAM_KITTY_GRAPHICS="0")
        for key in ("YAM_SESSION", "YAM_PANE", "BASH_ENV", "ENV"):
            env.pop(key, None)
        worker = root / "pane.py"
        worker.write_text(r"""import os, select, sys, tty
from pathlib import Path

tty.setraw(0)
os.write(1, b'\x1b[?2004h\x1b[?1004h')
width_path = Path(sys.argv[1] + '.width')
last = None
with open(sys.argv[1] + '.input', 'wb', buffering=0) as log:
    while True:
        width = os.get_terminal_size(0).columns
        if width != last:
            width_path.write_text(str(width))
            last = width
        if select.select([0], [], [], 0.02)[0]:
            data = os.read(0, 4096)
            if not data:
                break
            log.write(data)
""")
        command = f"exec {shlex.quote(sys.executable)} {shlex.quote(str(worker))}"
        (config / "config").write_text(f"default-command = {command} first\n")
        session = "paste-test"

        def control(action, *args, data=None):
            result = subprocess.run([yam, "pane", action, "--session", session, *args],
                                    env=env, cwd=home, input=data, capture_output=True, timeout=5)
            assert result.returncode == 0, (action, args, result.stdout, result.stderr)

        master, slave = os.openpty()
        resize(slave, 80)
        rd, wr = os.pipe()
        client = subprocess.Popen([yam, "session", "create", session], env=env, cwd=home,
                                  stdin=slave, stdout=wr, stderr=subprocess.PIPE, start_new_session=True)
        output = b""
        first, second = (root / f"{name}.input" for name in ("first", "second"))
        widths = [root / f"{name}.width" for name in ("first", "second")]
        gain, loss = b"\x1b[I", b"\x1b[O"
        start, end = b"\x1b[200~", b"\x1b[201~"

        def wait_for(predicate, label):
            nonlocal output
            deadline = time.monotonic() + 5
            while not predicate():
                assert time.monotonic() < deadline and client.poll() is None, (
                    label, client.returncode, output[-350:],
                    [(path.name, path.read_bytes()[-120:]) for path in (first, second) if path.exists()],
                )
                if select.select([rd], [], [], .02)[0]:
                    output = (output + os.read(rd, 8192))[-16384:]

        def input_bytes(data):
            assert os.write(master, data) == len(data)

        completed = False
        try:
            wait_for(lambda: b"\x1b[?1004h" in output and b"\x1b[?2004h" in output, "attach modes")
            control("split", "-v", "--", f"{command} second")
            wait_for(widths[1].exists, "second pane running")
            control("focus", "1")
            input_bytes(gain)
            wait_for(lambda: second.read_bytes() == gain, "second pane gains outer focus")
            control("focus", "0")
            wait_for(lambda: first.read_bytes() == gain and second.read_bytes() == gain + loss,
                     "first pane gains focus")

            matrix = (("retained", ()), ("round trip", ("1", "0")), ("switched", ("1",)))
            for i, (name, moves) in enumerate(matrix):
                expected = {path: path.read_bytes() for path in (first, second)}
                columns = 100 + 20 * i
                prelude = f"BEFORE{i}".encode()
                head = b"first line\n"
                tail = b"\x01d" + loss + b"last line"
                input_bytes(prelude + start + head)
                # Witness progress on both sides of the client. The prelude
                # reached the pane, and the rest of this PTY write has been
                # read by the client before it queues the resize. The pane
                # geometry then witnesses the daemon processing that frame.
                expected[first] += prelude
                wait_for(lambda: first.read_bytes().startswith(expected[first])
                         and fcntl.ioctl(slave, termios.FIONREAD, bytes(4)) == bytes(4),
                         (name, "opening input consumed"))
                resize(slave, columns)
                client.send_signal(signal.SIGWINCH)
                wait_for(lambda: all(path.read_text() == str(columns) for path in widths), (name, "panes resized"))
                # A direct PTY input fence must arrive alone: no part of an
                # open paste may already be ahead of it in the pane queue.
                open_fence = f"OPEN{i}".encode()
                control("send-keys", "--pane", "0", data=open_fence)
                expected[first] += open_fence
                wait_for(lambda: all(path.read_bytes() == data for path, data in expected.items()),
                         (name, "no premature paste"))

                active, inactive = first, second
                for target in moves:
                    control("focus", target)
                    expected[active] += loss
                    expected[inactive] += gain
                    wait_for(lambda: all(path.read_bytes() == data for path, data in expected.items()),
                             (name, "focus moved while paste was open"))
                    active, inactive = inactive, active

                after = f"AFTER{i}".encode()
                input_bytes(tail + end + after)
                wait_for(lambda: active.read_bytes().endswith(after), (name, "keys resume after paste"))
                # Fence the inactive pane's PTY queue too: anything misrouted
                # there before AFTER must precede these targeted bytes.
                fence = f"FENCE{i}".encode()
                control("send-keys", "--pane", "1" if inactive == second else "0", data=fence)
                wait_for(lambda: inactive.read_bytes().endswith(fence), (name, "inactive pane fence"))
                if not moves:
                    # The paste encoder replaces ESC with a space, rather
                    # than emitting the embedded sequence as a focus report.
                    expected[first] += start + head + b"\x01d [Olast line" + end
                expected[active] += after
                expected[inactive] += fence
                actual = {path: path.read_bytes() for path in expected}
                assert actual == expected, (name, actual, expected)
            completed = True
        finally:
            try:
                result = subprocess.run([yam, "session", "delete", session], env=env, cwd=home,
                                        capture_output=True, timeout=5)
                if completed:
                    assert result.returncode == 0, result.stderr
            finally:
                if client.poll() is None:
                    client.kill()
                client.wait(timeout=5)
                client.stderr.close()
                for fd in (master, slave, rd, wr):
                    os.close(fd)


cases = {"detach": detached_output, "resize": resize_storm,
         "kitty-stalled-write": lambda: kitty_probe(True), "kitty-late-reply": lambda: kitty_probe(False),
         "kitty-legacy": legacy_kitty, "paste-resize-focus": paste_resize_focus}
for case in sys.argv[2:] or cases:
    cases[case]()
    print(f"Client backpressure {case} passed")
