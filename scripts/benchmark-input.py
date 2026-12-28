"""Measure real terminal input latency and journal growth in live yam sessions."""

import argparse
import fcntl
import math
import os
import random
import select
import statistics
import struct
import subprocess
import sys
import tempfile
import termios
import time
import tty
from pathlib import Path

SESSION = "input-bench"
FRAME_END = b"\x1b[?2026l"
SIBLING_READY = b"bench-sibling-ready"
# Every cell changes between responses so an incremental frame emits the whole
# marker. The raw pane has kernel echo disabled; only the worker can emit it.
RESPONSES = {b"a": b"QWERTYUI", b"b": b"ASDFGHJK"}
JOURNAL_BATCHES = 10_000
LATENCY_SAMPLES = 200


def echo_worker():
    tty.setraw(0)
    subprocess.run([
        os.environ["YAM_BENCH_BIN"], "pane", "run", "-h", "--",
        sys.executable, str(Path(__file__).resolve()), "--sibling-worker",
        os.environ["YAM_BENCH_MODE"],
    ], stdout=subprocess.DEVNULL, check=True, timeout=5)
    while key := os.read(0, 1):
        os.write(1, b"\r" + RESPONSES[key])


def sibling_worker(mode):
    os.write(1, SIBLING_READY + b"\n")
    if mode == "idle":
        while True:
            time.sleep(1)
    # Keep the banner on the first row and overwrite the second with ~250
    # updates/s. The idle run uses the same split, with no output after setup.
    while True:
        for char in (b"z", b"v"):
            os.write(1, b"\r" + char * 48)
            time.sleep(0.004)


def wait_for_frame(fd, marker):
    deadline = time.monotonic() + 5
    tail = b""
    wanted = marker
    while (remaining := deadline - time.monotonic()) > 0:
        if not select.select([fd], [], [], remaining)[0]:
            break
        chunk = os.read(fd, 16_384)
        observed = time.perf_counter_ns()
        if not chunk:
            break
        data = tail + chunk
        if (index := data.find(wanted)) != -1:
            if wanted == FRAME_END or FRAME_END in data[index + len(wanted):]:
                return observed
            wanted = FRAME_END
            data = data[index + len(marker):]
        tail = data[-(len(wanted) - 1):]
    raise RuntimeError(f"timed out waiting for {marker!r} in a complete frame")


def measure(binary, mode, batches, samples):
    with tempfile.TemporaryDirectory(prefix="yam-input-", dir="/tmp") as tmp:
        root = Path(tmp)
        runtime = root / "run"
        runtime.mkdir(mode=0o700)
        config = root / "config" / "yam"
        config.mkdir(parents=True)
        (config / "config").write_text('default-command = exec "$YAM_BENCH_PYTHON" "$YAM_BENCH_SCRIPT" --echo-worker\n')
        env = {
            "HOME": tmp,
            "XDG_RUNTIME_DIR": str(runtime),
            "XDG_CONFIG_HOME": str(root / "config"),
            "SHELL": "/bin/sh",
            "TERM": "xterm-256color",
            "PATH": os.defpath,
            "YAM_KITTY_GRAPHICS": "0",
            "YAM_BENCH_PYTHON": sys.executable,
            "YAM_BENCH_SCRIPT": str(Path(__file__).resolve()),
            "YAM_BENCH_BIN": str(binary),
            "YAM_BENCH_MODE": mode,
        }
        master, slave = os.openpty()
        with os.fdopen(master, "r+b", buffering=0), os.fdopen(slave, "r+b", buffering=0) as slave_file:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 120, 0, 0))
            client = subprocess.Popen([binary, "session", "create", SESSION], env=env, cwd=root,
                                      stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
            slave_file.close()
            try:
                wait_for_frame(master, SIBLING_READY)
                journal, = (root / ".yam" / "sessions").glob("*/events.log")

                def probe(index):
                    key = b"a" if index % 2 == 0 else b"b"
                    start = time.perf_counter_ns()
                    if os.write(master, key) != 1:
                        raise RuntimeError("short write to input PTY")
                    return wait_for_frame(master, RESPONSES[key]) - start

                probe(0)  # Warm up the input path before measuring.
                rng = random.Random(0)
                latencies = []
                for i in range(1, samples + 1):
                    # Vary phase relative to the renderer's 8 ms cadence.
                    time.sleep(rng.uniform(0.001, 0.017))
                    latencies.append(probe(i))

                before = journal.stat().st_size
                # Wait for each rendered response before sending the next byte:
                # the client cannot coalesce several keys into one input batch.
                for i in range(samples + 1, samples + batches + 1):
                    probe(i)
                growth = journal.stat().st_size - before
                p50 = statistics.median(latencies)
                p95 = sorted(latencies)[math.ceil(samples * 0.95) - 1]
                return growth, p50 / 1e6, p95 / 1e6
            finally:
                try:
                    subprocess.run([binary, "session", "delete", SESSION], env=env,
                                   capture_output=True, timeout=5, check=sys.exc_info()[0] is None)
                finally:
                    if client.poll() is None:
                        client.kill()
                    client.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("yam", nargs="+", type=Path, help="path(s) to ReleaseSafe yam executables")
    parser.add_argument("-n", "--batches", type=int, default=JOURNAL_BATCHES,
                        help="journal measurement batches per scenario (default: %(default)s)")
    parser.add_argument("--samples", type=int, default=LATENCY_SAMPLES,
                        help="paced latency samples per scenario (default: %(default)s)")
    args = parser.parse_args()
    if not 1 <= args.batches <= JOURNAL_BATCHES or not 1 <= args.samples <= LATENCY_SAMPLES:
        parser.error(f"batches must be in 1..{JOURNAL_BATCHES}; samples in 1..{LATENCY_SAMPLES}")
    for binary in args.yam:
        print(f"{binary} ({args.batches:,} input batches, {args.samples} latency samples per scenario)", flush=True)
        for mode in ("idle", "output"):
            growth, p50, p95 = measure(binary.resolve(), mode, args.batches, args.samples)
            print(f"  {mode:6}  journal +{growth:,} B ({growth / args.batches:.1f} B/batch)"
                  f"  key-to-echo p50 {p50:.2f} ms  p95 {p95:.2f} ms", flush=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["--echo-worker"]:
        echo_worker()
    elif sys.argv[1:2] == ["--sibling-worker"]:
        sibling_worker(sys.argv[2])
    else:
        main()
