"""Measure fresh CLI launch to first complete pane frame and shell prompt.

Usage: python3 scripts/benchmark-startup.py [-n 40] /path/to/yam [/path/to/other/yam]
Build ReleaseFast binaries first. Samples alternate across binaries; cleanup,
PTY setup and the first (warmup) launch of each binary are not timed/reported.
"""

import argparse
import fcntl
import math
import os
from pathlib import Path
import select
import statistics
import struct
import subprocess
import tempfile
import termios
import time


FRAME_END = b"\x1b[?2026l"
PROMPT = b"yam-startup-ready> "


def sample(yam, env):
    master, slave = os.openpty()
    process = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 120, 0, 0))
        start = time.perf_counter_ns()
        process = subprocess.Popen([yam, "session", "create", "startup-bench"],
                                   env=env, stdin=slave, stdout=slave, stderr=slave,
                                   start_new_session=True)
        output = bytearray()
        pane = None
        deadline = time.monotonic() + 5
        while process.poll() is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                break
            output.extend(os.read(master, 8192))
            now = time.perf_counter_ns()
            end = output.find(FRAME_END)
            if end != -1 and pane is None:
                pane = now - start
            prompt = output.find(PROMPT)
            if prompt != -1 and output.find(FRAME_END, prompt) != -1:
                return pane, now - start
        raise RuntimeError(f"{yam}: no shell prompt: {output[-500:]!r}")
    finally:
        if process is not None:
            try:
                subprocess.run([yam, "session", "delete", "startup-bench"], env=env,
                               capture_output=True, timeout=5, check=True)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
        os.close(slave)
        os.close(master)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-n", type=int, default=40, help="samples per binary")
    parser.add_argument("yam", nargs="+", type=Path)
    args = parser.parse_args()
    if args.n < 1:
        parser.error("-n must be positive")
    binaries = [path.resolve() for path in args.yam]
    samples = [[] for _ in binaries]
    with tempfile.TemporaryDirectory(prefix="yam-startup-", dir="/tmp") as tmp:
        runtime = Path(tmp, "run")
        runtime.mkdir(mode=0o700)
        # No user rc files/config; measure yam and an interactive system shell.
        env = dict(HOME=tmp, XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=tmp,
                   SHELL="/bin/sh", TERM="xterm-256color", PATH=os.defpath,
                   PS1=PROMPT.decode())
        for i in range(args.n + 1):
            for binary, results in zip(binaries, samples):
                result = sample(binary, env)
                if i > 0:
                    results.append(result)

    for binary, results in zip(binaries, samples):
        print(f"{binary} ({args.n} samples)")
        for label, values in zip(("first pane", "shell prompt"), zip(*results)):
            p95 = sorted(values)[math.ceil(len(values) * .95) - 1]
            print(f"  {label:12s} p50 {statistics.median(values) / 1e6:7.2f} ms"
                  f"  p95 {p95 / 1e6:7.2f} ms")


if __name__ == "__main__":
    main()
