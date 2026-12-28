"""Exercise launch, wait, and capture against an isolated live yam daemon."""
import fcntl
import json
import os
import pty
import re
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
from pathlib import Path


def session_ids(output):
    return re.findall(rb"(?m)^([0-9a-f-]{36})\s", output)


def read_until(fd, needle):
    deadline = time.monotonic() + 8
    tail = b""
    while time.monotonic() < deadline:
        if select.select([fd], [], [], 0.05)[0]:
            tail = (tail + os.read(fd, 8192))[-16384:]
            if needle in tail:
                return
    raise AssertionError(f"missing {needle!r} in {tail[-500:]!r}")


def exercise(binary, root):
    runtime = root / "run"
    runtime.mkdir(mode=0o700)
    env = dict(os.environ, HOME=str(root), XDG_RUNTIME_DIR=str(runtime),
               XDG_CONFIG_HOME=str(root / "config"), SHELL="/bin/sh",
               TERM="xterm-256color", PS1="YAM_RUN_TEST> ")
    for key in ("YAM_SESSION", "YAM_PANE", "BASH_ENV", "ENV"):
        env.pop(key, None)

    def yam(*args, context=env, data=None, check=True):
        result = subprocess.run([binary, *args], env=context, cwd=root,
                                input=data, capture_output=True, timeout=10, check=False)
        if check and result.returncode:
            raise AssertionError((args, result.stdout, result.stderr))
        return result

    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(root)
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 300, 0, 0))
        os.execve(binary, [binary], env)

    try:
        read_until(fd, b"YAM_RUN_TEST>")
        loc = root / "location.json"
        os.write(fd, f"{shlex.quote(binary)} whoami --json > {shlex.quote(str(loc))}\r".encode())
        deadline = time.monotonic() + 8
        while not (loc.exists() and loc.stat().st_size) and time.monotonic() < deadline:
            time.sleep(0.02)
        source = json.loads(loc.read_bytes())
        session = source["session_id"]
        inherited = dict(env, YAM_SESSION=session, YAM_PANE=source["pane_ref"])
        yam("window", "create", "foreground", "--session", session)

        # An external control client can close the selected window while an
        # attached client is displaying its picker. Dismiss the stale view and
        # verify both control and terminal input still work afterwards.
        windows = yam("window", "list", "--session", session).stdout
        match = re.search(rb"window_id=(\d+)\tname=foreground\t", windows)
        assert match, windows
        os.write(fd, b"\x01w")
        read_until(fd, b"foreground")
        yam("window", "close", "--session", session, "--window", match.group(1).decode())
        os.write(fd, b"\x1b")
        yam("window", "create", "foreground", "--session", session)

        def launch(*argv):
            return json.loads(yam("pane", "run", "--cwd", str(root), "--", *argv,
                                  context=inherited).stdout)

        def wait(run, delay="4000", check=True):
            result = yam("pane", "wait", run["pane_ref"], "--session", session,
                         "--timeout-ms", delay, check=check)
            return result.returncode, json.loads(result.stdout)

        def capture(run):
            return json.loads(yam("pane", "capture", run["pane_ref"],
                                  "--session", session).stdout)

        # A named run gets a separate window, even while the picker is open
        # and a different window is selected. A worker can delegate again.
        os.write(fd, b"\x01w")
        read_until(fd, b"foreground")
        task = json.loads(yam("window", "run", "review-task", "--cwd", str(root), "--",
                              "/bin/sh", "-c", '"$1" window report blocked "Need a scope decision" && IFS= read -r reply',
                              "worker", binary, context=inherited).stdout)
        assert task["session_id"] == session and task["window_id"] != source["window_id"], task
        read_until(fd, "review-task ← main".encode())
        running = yam("pane", "reap", task["pane_ref"], "--session", session, check=False)
        assert running.returncode and b"has not exited and drained" in running.stderr, running

        def reports(context=inherited):
            return json.loads(yam("window", "reports", context=context).stdout)

        deadline = time.monotonic() + 5
        blocked_report = []
        while not blocked_report and time.monotonic() < deadline:
            blocked_report = reports()
            if not blocked_report:
                time.sleep(0.02)
        assert blocked_report == [{"window_id": task["window_id"], "name": "review-task",
                                   "kind": "blocked", "text": "Need a scope decision"}], blocked_report
        delivered = 'Review result: "a ; * b"\nNo changes made.'
        reply = json.loads(yam("window", "run", "reporter", "--", binary,
                               "window", "report", "result", delivered, context=inherited).stdout)
        assert wait(reply)[1]["status"]["exit"] == {"exited": 0}
        assert reports() == blocked_report + [{"window_id": reply["window_id"], "name": "reporter",
                                               "kind": "result", "text": delivered}]
        assert "Review result:" not in capture(source)["text"]
        assert "Review result:" not in capture(reply)["text"]
        yam("pane", "reap", reply["pane_ref"], "--session", session)
        assert reports() == blocked_report
        no_parent = yam("window", "report", "result", "not a worker", context=inherited, check=False)
        assert no_parent.returncode and b"no live launching pane" in no_parent.stderr, no_parent

        nested = json.loads(yam("window", "run", "nested-task", "--session", session,
                                "--from", task["pane_ref"], "--cwd", str(root), "--",
                                "/bin/sh", "-c", 'test "$PWD" = "$1" || exit 9; '
                                'IFS= read -r reply; printf "%s %s\\n" "$2" "$reply"; exit 7',
                                "worker", str(root), "a ; * b").stdout)
        task_context = dict(inherited, YAM_PANE=task["pane_ref"])
        nested_context = dict(inherited, YAM_PANE=nested["pane_ref"])
        yam("window", "report", "result", "Nested report", context=nested_context)
        assert reports() == blocked_report
        assert not reports(nested_context)
        assert reports(task_context) == [{"window_id": nested["window_id"], "name": "nested-task",
                                          "kind": "result", "text": "Nested report"}]
        yam("window", "report", "result", "Updated report", context=nested_context)
        assert [report["text"] for report in reports(task_context)] == ["Updated report"]
        windows = yam("window", "list", "--session", session).stdout
        assert b"name=foreground\tpanes=1\tfocused=1" in windows, windows
        assert b"name=main\tpanes=1\tfocused=0" in windows, windows
        assert f"name=review-task\tpanes=1\tfocused=0\tparent_window_id={source['window_id']}".encode() in windows, windows
        assert f"name=nested-task\tpanes=1\tfocused=0\tparent_window_id={task['window_id']}".encode() in windows, windows
        read_until(fd, "nested-task ← review-task".encode())
        yam("window", "rename", "renamed-task", "--session", session, "--window", str(task["window_id"]))
        # The renderer can repaint only the differing suffix on rename.
        read_until(fd, b"named-task")
        os.write(fd, b"\x1b")
        yam("window", "close", "--session", session, "--window", str(task["window_id"]))
        replacement = yam("window", "create", "replacement", "--session", session).stdout
        assert f"window_id={task['window_id']}\n".encode() in replacement, replacement
        nested_window = yam("window", "list", "--session", session, "--window", str(nested["window_id"])).stdout
        assert b"name=nested-task" in nested_window and b"parent_window_id" not in nested_window, nested_window
        orphan = yam("window", "report", "result", "cannot reroute", context=nested_context, check=False)
        assert orphan.returncode and b"no live launching pane" in orphan.stderr, orphan
        assert not reports()
        yam("pane", "send-keys", "--session", session, "--window", str(nested["window_id"]),
            "--pane", str(nested["pane_id"]), data=b"still running\n")
        assert wait(nested) == (0, {"timed_out": False, "status": {"exit": {"exited": 7}, "output": "eof"}})
        assert capture(nested)["text"].endswith("a ; * b still running")
        stale = yam("window", "run", "not-created", "--session", session, "--from", task["pane_ref"],
                    "--", "/bin/echo", check=False)
        assert stale.returncode and not stale.stdout, stale
        stale = yam("pane", "reap", task["pane_ref"], "--session", session, check=False)
        assert stale.returncode, stale
        yam("pane", "reap", nested["pane_ref"], "--session", session)
        windows = yam("window", "list", "--session", session).stdout
        assert b"name=nested-task" not in windows and b"name=replacement" in windows, windows
        yam("window", "close", "--session", session, "--window", str(task["window_id"]))
        yam("window", "focus", match.group(1).decode(), "--session", session)

        # Launch beside an inherited pane in an inactive window. Use a space,
        # an empty argument, and shell punctuation to catch accidental joining.
        run = launch("/bin/sh", "-c",
                     'test "$PWD" = "$3" && test -z "$1" || exit 9; '
                     'printf "first\\n\\033[31mfinal %s\\033[0m\\n" "$2"; exit 7',
                     "test", "", "a ; * b", str(root))
        assert run["window_id"] == source["window_id"], run
        assert run["pane_id"] != source["pane_id"], run
        assert wait(run) == (0, {"timed_out": False, "status": {"exit": {"exited": 7}, "output": "eof"}})
        assert capture(run) == {"text": "first\nfinal a ; * b", "truncated": False}
        windows = yam("window", "list", "--session", session).stdout
        assert b"name=foreground\tpanes=1\tfocused=1" in windows, windows
        panes = yam("pane", "list", "--session", session, "--window", str(run["window_id"])).stdout
        assert f"pane_id={run['pane_id']}\twindow_id={run['window_id']}\tfocused=0".encode() in panes, panes

        blocked = launch("/bin/sh", "-c", "IFS= read -r line; printf '%s\\n' \"$line\"")
        code, timed = wait(blocked, "150", check=False)
        assert code and timed["timed_out"], timed
        yam("session", "detach", "--session", session)
        yam("pane", "send-keys", "--session", session, "--window", str(blocked["window_id"]),
            "--pane", str(blocked["pane_id"]), data=b"after timeout\n")
        assert wait(blocked) == (0, {"timed_out": False, "status": {"exit": {"exited": 0}, "output": "eof"}})
        assert "after timeout" in capture(blocked)["text"]
        # Release the pane's layout space and prove its old reference cannot
        # be used for capture while the same daemon is still available.
        yam("pane", "close", str(blocked["pane_id"]), "--session", session, "--window", str(blocked["window_id"]))
        stale = yam("pane", "capture", blocked["pane_ref"], "--session", session, check=False)
        assert stale.returncode and not stale.stdout, stale

        killed = launch("/bin/sh", "-c", "kill -TERM $$")
        assert wait(killed) == (0, {"timed_out": False, "status": {"exit": {"signaled": signal.SIGTERM}, "output": "eof"}})
        # A full escaped response straddles two frames. The newest line must
        # survive byte truncation, including when socket reads coalesce frames.
        noisy = launch(sys.executable, "-c",
                       'print((chr(34) * 270 + "\\n") * 170, end=""); print("FINAL_OUTPUT_SENTINEL")')
        assert wait(noisy)[0] == 0
        for _ in range(6):
            response = yam("pane", "capture", noisy["pane_ref"], "--session", session).stdout
            assert len(response) > 65536
            tail = json.loads(response)
            assert tail["truncated"] and tail["text"].endswith("FINAL_OUTPUT_SENTINEL")
        # Keep the slave open after the launched leader exits. The worker
        # ignores HUP/TERM; its private test socket must close when yam closes
        # the pane, not just when this test finally releases the connection.
        worker = """
import os, signal, socket, sys
signal.signal(signal.SIGHUP, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)
read_ack, write_ack = os.pipe()
if os.fork():
    os.close(write_ack)
    assert os.read(read_ack, 1) == b'1'
    os._exit(0)
os.close(read_ack)
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
    connection.connect(sys.argv[1])
    connection.sendall(b'ready')
    os.write(write_ack, b'1')
    os.close(write_ack)
    connection.recv(1)
"""
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            path = str(root / "worker.sock")
            listener.bind(path)
            listener.listen(1)
            listener.settimeout(5)
            remaining = launch(sys.executable, "-c", worker, path)
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(5)
                assert connection.recv(5, socket.MSG_WAITALL) == b"ready"
                code, draining = wait(remaining, "400", check=False)
                assert draining["status"]["exit"] == {"exited": 0}, draining
                output = draining["status"]["output"]
                # Darwin can revoke the slave on leader exit; Linux can
                # instead keep it open until the last holder is gone.
                assert output in ("eof", "open"), draining
                assert bool(code) == draining["timed_out"] == (output == "open"), draining
                yam("pane", "close", str(remaining["pane_id"]), "--session", session,
                    "--window", str(remaining["window_id"]))
                assert connection.recv(1) == b"", "worker survived its pane closing"
        print("PASS: named window delegation and reports, pane launch, wait, focus, detach, capture, and cleanup")
    finally:
        for entry in session_ids(yam("sessions", "list", check=False).stdout):
            yam("session", "delete", entry.decode(), check=False)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)
        os.close(fd)


with tempfile.TemporaryDirectory(prefix="yam-run-", dir="/tmp") as path:
    exercise(str(Path(sys.argv[1]).resolve()), Path(path).resolve())
