#!/usr/bin/env python3
"""Show four physical key presses as hex, or query current Kitty flags."""
import argparse
import os
import select
import sys
import termios
import time
import tty

KEYS = ("Ctrl-I", "Tab", "Shift-Enter", "Enter")
PUSH, POP, QUERY = b"\x1b[>1u", b"\x1b[<1u", b"\x1b[?u"


def read_burst(fd, deadline):
    data = b""
    while len(data) < 64:
        remaining = max(0, deadline - time.monotonic())
        if not select.select([fd], [], [], min(0.1, remaining) if data else remaining)[0]:
            break
        part = os.read(fd, 64 - len(data))
        if not part:
            break
        data += part
        if data in (b"\x03", b"\x1b[99;5u"):  # legacy or Kitty Ctrl-C
            raise KeyboardInterrupt
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--legacy", action="store_true", help="do not push Kitty flag 1")
    mode.add_argument("--flags", action="store_true", help="query only; run outside yam for outer flags")
    args = parser.parse_args()
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        parser.error("stdin and stdout must be a terminal")

    fd, out = sys.stdin.fileno(), sys.stdout.fileno()
    old = termios.tcgetattr(fd)
    pushed = False
    try:
        tty.setraw(fd)
        if args.flags:
            os.write(out, QUERY)
            response = read_burst(fd, time.monotonic() + 2)
            os.write(out, f"flags reply: {response.hex(' ') or '(none)'}\r\n".encode())
            return

        if not args.legacy:
            os.write(out, PUSH)
            pushed = True
        deadline = time.monotonic() + 30
        for key in KEYS:
            os.write(out, f"Press {key}: ".encode())
            data = read_burst(fd, deadline)
            os.write(out, f"bytes: {data.hex(' ') or '(timed out)'}\r\n".encode())
            if not data:
                return 1
    except KeyboardInterrupt:
        os.write(out, b"\r\nCancelled\r\n")
        return 130
    finally:
        try:
            if pushed:
                os.write(out, POP)
        finally:
            termios.tcsetattr(fd, termios.TCSANOW, old)
            termios.tcflush(fd, termios.TCIFLUSH)


if __name__ == "__main__":
    sys.exit(main())
