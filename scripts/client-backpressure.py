"""Exercise the real attach client with an isolated socket peer and PTY input."""
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import tempfile
import termios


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
def attachment():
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
        env = dict(os.environ, HOME=home, XDG_RUNTIME_DIR=home, YAM_KITTY_KEYS="0",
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
                peer, _ = listener.accept()
                with peer:
                    peer.settimeout(5)
                    assert receive(peer)[0] == 1
                    peer.sendall(frame(7))
                    setup = bytearray()
                    while b"\x1b[?1004h" not in setup:
                        assert select.select([rd], [], [], 5)[0], setup
                        setup.extend(os.read(rd, 4096))
                    assert termios.tcgetattr(slave) != saved
                    yield client, peer, master, slave, wr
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


def detached_output():
    with attachment() as (client, peer, _, _, wr):
        # Fill the pipe after startup and never drain it. The second frame will
        # not fit into staging, even if poll happened to notice the first.
        os.set_blocking(wr, False)
        for chunk in (b"A" * 4096, b"A"):
            try:
                while True:
                    os.write(wr, chunk)
            except BlockingIOError:
                pass
        peer.sendall(frame(9, b"B" * maximum) + frame(9, b"C" * maximum))
        peer.close()
        assert client.wait(timeout=2) == 0, client.stderr.read()


detached_output()
print("Client backpressure detach passed")
