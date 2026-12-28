"""Exercise the real attach client with an isolated socket peer and PTY input."""
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import select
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
                    # Darwin marks PENDIN on a raw-to-canonical transition
                    # until the line discipline next receives input.
                    pendin = getattr(termios, "PENDIN", 0)
                    restored[3] = (restored[3] & ~pendin) | (saved[3] & pendin)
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


cases = {"detach": detached_output, "resize": resize_storm,
         "kitty-stalled-write": lambda: kitty_probe(True), "kitty-late-reply": lambda: kitty_probe(False),
         "kitty-legacy": legacy_kitty}
for case in sys.argv[2:] or cases:
    cases[case]()
    print(f"Client backpressure {case} passed")
