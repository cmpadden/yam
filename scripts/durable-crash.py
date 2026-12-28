"""Real process death at torn/flushed/published boundaries and live PTY retry."""
import fcntl
import os
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

fixture, yam = (str(Path(value).resolve()) for value in sys.argv[1:3])


def environment(directory, runtime):
    env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=str(runtime),
               XDG_CONFIG_HOME=str(Path(directory) / "config"))
    env.pop("YAM_SESSION", None)
    return env


def start(arguments, env):
    process = subprocess.Popen([fixture, *arguments], env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
    try:
        if not select.select([process.stdout], [], [], 15)[0]:
            raise RuntimeError("fixture did not reach readiness boundary")
        ready = process.stdout.readline().strip()
        if not ready.startswith("READY "):
            raise RuntimeError(f"fixture failed: {ready}; {process.stderr.read()}")
        return process, ready.removeprefix("READY ")
    except BaseException:
        stop(process)
        raise


def stop(process):
    if process.poll() is None:
        process.kill()
        process.wait(timeout=5)
    process.stdout.close()
    process.stderr.close()


def wait_stopped(process):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(process.pid)],
                               capture_output=True, text=True, timeout=5, check=False).stdout
        if "T" in state:
            return
        if process.poll() is not None:
            raise RuntimeError("fixture exited before crash boundary")
        time.sleep(0.01)
    raise RuntimeError("fixture did not stop at requested crash boundary")


def command(env, *arguments):
    result = subprocess.run([yam, *arguments], env=env, capture_output=True,
                            text=True, timeout=15, check=False)
    if result.returncode:
        raise subprocess.CalledProcessError(result.returncode, result.args,
                                            output=result.stdout, stderr=result.stderr)
    return result.stdout


def wait_live(env, session="crash-test"):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        try:
            output = command(env, "session", "inspect", "--session", session)
            return dict(line.split("=", 1) for line in output.splitlines())
        except subprocess.CalledProcessError:
            time.sleep(0.02)
    raise RuntimeError("live daemon did not accept control requests")


def drain_terminal(fd, sink=None):
    for _ in range(8):
        if not select.select([fd], [], [], 0)[0]:
            return
        try:
            chunk = os.read(fd, 65536)
            if sink is not None:
                sink.extend(chunk)
        except OSError:
            return


def expect_resize_redraw(master, columns, rows):
    # A full frame must clear stale cells and draw the split at the new
    # midpoint, including on the bottom row.
    begin = b"\x1b[?2026h"
    end = b"\x1b[?2026l"
    clear = b"\x1b[2J"
    row = f"\x1b[{rows};1H".encode()
    separator = "│".encode()
    deadline = time.monotonic() + 5
    captured = bytearray()
    while time.monotonic() < deadline:
        if not select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
            break
        captured.extend(os.read(master, 65536))
        parts = captured.split(end)
        for part in parts[:-1]:
            frame = part.rsplit(begin, 1)[-1]
            if clear in frame and row in frame:
                bottom, found, _ = frame.split(row, 1)[1].partition(separator)
                if found and bottom.count(b" ") == (columns - 1) // 2:
                    return
        captured = bytearray(parts[-1])
    raise AssertionError(f"no complete split redraw at {columns}x{rows} without input")


def detach_regression(env, arguments, session="crash-test", action=None, expected_panes=1, resize=False, hangup=False, rows=24):
    master, slave = os.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, 80, 0, 0))
    original = termios.tcgetattr(slave)
    client = subprocess.Popen([yam, *arguments], env=env,
                              stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
    captured = bytearray()
    try:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            drain_terminal(master, captured)
            if client.poll() is not None:
                drain_terminal(master, captured)
                detail = captured.decode("utf-8", errors="replace").strip()
                raise RuntimeError(f"terminal client exited before attach (status {client.returncode}): {detail!r}")
            if not (termios.tcgetattr(slave)[3] & termios.ICANON) and wait_live(env, session)["attached"] == "1":
                break
            time.sleep(0.01)
        else:
            raise RuntimeError("terminal client did not attach")
        if action:
            os.write(master, action)
            while time.monotonic() < deadline:
                drain_terminal(master)
                if command(env, "pane", "list", "--session", session).count("pane_id=") == expected_panes:
                    break
                time.sleep(0.01)
            else:
                raise RuntimeError("prefix mutation did not complete")
        if resize:
            # start_new_session leaves the test client without a controlling
            # TTY, so deliver the notification a real terminal would send.
            drain_terminal(master)
            # The last notification models a coalesced shrink/grow whose
            # final dimensions match the last size sent to the daemon.
            for columns, rows in ((40, 12), (80, 24), (80, 24)):
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
                os.kill(client.pid, signal.SIGWINCH)
                expect_resize_redraw(master, columns, rows)
        if hangup:
            # This client has no controlling TTY; deliver the hangup a terminal
            # close would send and wait for the daemon to notice the closed socket.
            client.send_signal(signal.SIGHUP)
            assert client.wait(timeout=5) == -signal.SIGHUP
            while time.monotonic() < deadline:
                if wait_live(env, session)["attached"] == "0":
                    return
                time.sleep(0.01)
            raise AssertionError("daemon did not detach after terminal hangup")
        os.write(master, b"\x01d")
        while client.poll() is None and time.monotonic() < deadline:
            drain_terminal(master)
            time.sleep(0.01)
        client.wait(timeout=1)
        assert client.returncode == 0, "prefix-d client failed instead of restoring the terminal"
        assert termios.tcgetattr(slave)[3] == original[3], "detach did not restore terminal modes"
        assert wait_live(env, session)["attached"] == "0"
        drain_terminal(master, captured)
        return bytes(captured)
    finally:
        if client.poll() is None:
            client.kill()
            client.wait(timeout=5)
        os.close(slave)
        os.close(master)


def expect_terminal_error(env, message, *arguments):
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        result = subprocess.run([yam, *arguments], env=env, stdin=slave,
                                capture_output=True, text=True, timeout=5, check=False)
        assert result.returncode == 1 and message in result.stderr, (arguments, result.stderr)
    finally:
        os.close(slave)
        os.close(master)


# Short roots stay within Unix-socket path limits. Never touch the user's state.
for scenario in ("partial", "committed", "published", "checkpoint-before", "checkpoint-after",
                 "no-checkpoint", "corrupt-checkpoint"):
    with tempfile.TemporaryDirectory(prefix="yam-crash-", dir="/tmp") as directory:
        runtime = Path(directory) / "run"
        runtime.mkdir(mode=0o700)
        env = environment(directory, runtime)
        writer, session_id = start(["write", scenario], env)
        try:
            if scenario in ("partial", "committed", "checkpoint-before", "checkpoint-after"):
                wait_stopped(writer)
            checkpoint = Path(directory) / ".yam" / "sessions" / session_id / "checkpoint"
            before = checkpoint.read_bytes()
            os.kill(writer.pid, signal.SIGKILL)
            writer.wait(timeout=5)
            assert writer.returncode == -signal.SIGKILL
            assert checkpoint.read_bytes() == before
            if scenario == "no-checkpoint":
                checkpoint.unlink()
            elif scenario == "corrupt-checkpoint":
                checkpoint.write_bytes(b"broken projection\n")
            for _ in range(2):
                result = subprocess.run([fixture, "restore", session_id, scenario], env=env,
                                        capture_output=True, text=True, timeout=15, check=True)
                assert result.stdout.strip() == "RESTORED"
            assert not checkpoint.with_name("checkpoint.tmp").exists()
            command(env, "session", "delete", session_id)
            assert not checkpoint.parent.exists()
            print(f"durable crash recovery: {scenario} SIGKILL + fresh-process replay passed")
        finally:
            stop(writer)

with tempfile.TemporaryDirectory(prefix="yam-live-", dir="/tmp") as directory:
    runtime = Path(directory) / "run"
    runtime.mkdir(mode=0o700)
    env = environment(directory, runtime)
    writer, session_id = start(["live"], env)
    try:
        state = wait_live(env)
        metadata = runtime / "yam" / f"{session_id}.meta"
        original_metadata = metadata.read_bytes()
        metadata.unlink()
        rejected = subprocess.run([yam, "session", "delete", session_id], env=env,
                                  capture_output=True, text=True, timeout=15, check=False)
        assert rejected.returncode != 0 and "already live" in rejected.stderr
        assert (Path(directory) / ".yam" / "sessions" / session_id / "events.log").exists()
        metadata.write_bytes(original_metadata)
        metadata.chmod(0o600)
        envelope = ["request", "11" * 16, state["journal_next_sequence"],
                    "pane", "split", "-v", "--session", "crash-test"]
        first = command(env, *envelope)
        assert command(env, *envelope) == first
        assert command(env, "pane", "list", "--session", "crash-test").count("pane_id=") == 2
        os.kill(writer.pid, signal.SIGKILL)
        writer.wait(timeout=5)
    finally:
        stop(writer)
    config = Path(directory) / "config" / "yam"
    config.mkdir(parents=True)
    sentinel = Path(directory) / "must-not-run"
    (config / "config").write_text(f"default-command = touch {sentinel}; exec /bin/sh\n")
    restored, recovered_id = start(["live-restore", session_id], env)
    try:
        assert recovered_id == session_id
        wait_live(env)
        assert command(env, *envelope) == first
        assert command(env, "pane", "list", "--session", "crash-test").count("pane_id=") == 2
        time.sleep(0.1)
        assert not sentinel.exists(), "recovery executed the configured default command"
        try:
            command(env, "session", "delete", "crash-test")
        except subprocess.CalledProcessError as error:
            raise RuntimeError(f"delete failed: {error.stderr}") from error
        restored.wait(timeout=5)
        assert restored.returncode == 0
        assert not (Path(directory) / ".yam" / "sessions" / session_id).exists()
        print("durable crash recovery: live PTYs + retry receipt + ordered deletion passed")
    finally:
        stop(restored)

with tempfile.TemporaryDirectory(prefix="yam-detach-", dir="/tmp") as directory:
    runtime = Path(directory) / "run"
    runtime.mkdir(mode=0o700)
    env = environment(directory, runtime)
    expect_terminal_error(env, "session not found", "attach")
    daemon, session_id = start(["live"], env)
    try:
        wait_live(env)
        pane_env = dict(env, YAM_SESSION=session_id)
        sessions = command(env, "sessions", "list")
        for arguments in ((), ("session", "create", "nested"), ("attach",),
                          ("session", "attach", session_id)):
            expect_terminal_error(pane_env, "already inside a yam session", *arguments)
        assert command(pane_env, "sessions", "list") == sessions
        assert "pane_id=" in command(pane_env, "pane", "list", "--session", session_id)
        assert b"yam: backend version" not in detach_regression(env, ["attach"])
        metadata = runtime / "yam" / f"{session_id}.meta"
        original = metadata.read_bytes()
        legacy = b"".join(line for line in original.splitlines(keepends=True)
                          if not line.startswith(b"backend_version="))
        assert original != legacy, "daemon didn't publish its build version"
        # A v1 record without the optional field models a pre-upgrade daemon;
        # the socket handshake is the same for all three cases.
        metadata.write_bytes(legacy)
        assert b"yam: backend version unknown" in detach_regression(env, ["attach"])
        metadata.write_bytes(legacy + b"backend_version=older-test-build\n")
        assert b"yam: backend version differs (older-test-build)" in detach_regression(env, ["attach"])
        try:
            detach_regression(env, [], session="session")
            assert wait_live(env)["attached"] == "0"
            expect_terminal_error(env, "multiple live sessions", "attach")
        finally:
            if len(command(env, "sessions", "list").splitlines()) > 2:
                command(env, "session", "delete", "session")
        detach_regression(env, ["attach", session_id], action=b"\x01s", expected_panes=2, resize=True)
        detach_regression(env, ["session", "attach", "crash-test"], action=b"\x01c", expected_panes=3)
        command(env, "session", "delete", "crash-test")
        daemon.wait(timeout=5)
        assert daemon.returncode == 0
        print("session CLI: creation, attach version notices, idle resize, and prefix-d detach passed")
    finally:
        stop(daemon)

with tempfile.TemporaryDirectory(prefix="yam-tall-", dir="/tmp") as directory:
    runtime = Path(directory) / "run"
    runtime.mkdir(mode=0o700)
    env = dict(environment(directory, runtime), SHELL="/bin/sh")
    session = "tall-recovery"
    try:
        detach_regression(env, ["session", "create", session], session=session, rows=160)
        session_id = wait_live(env, session)["session_id"]
        for _ in range(5):
            command(env, "pane", "split", "-v", "--session", session)
        assert command(env, "pane", "list", "--session", session).count("pane_id=") == 6
        metadata = runtime / "yam" / f"{session_id}.meta"
        pid = int(next(line[4:] for line in metadata.read_text().splitlines() if line.startswith("pid=")))
        os.kill(pid, signal.SIGKILL)

        state = Path(directory) / ".yam" / "sessions" / session_id
        events = (state / "events.log").read_bytes()
        checkpoint = (state / "checkpoint").read_bytes()
        sentinel = Path(directory) / "shell-started"
        shell = Path(directory) / "restore-shell"
        shell.write_text(f'#!/bin/sh\ntouch "{sentinel}"\nexec /bin/sh\n')
        shell.chmod(0o700)
        restore_env = dict(env, SHELL=str(shell))
        expect_terminal_error(restore_env, "terminal is too small for the pane layout", "attach", session_id)
        assert not sentinel.exists(), "an impossible restore launched shells"
        assert not metadata.exists(), "an impossible restore published live metadata"
        assert (state / "events.log").read_bytes() == events
        assert (state / "checkpoint").read_bytes() == checkpoint

        detach_regression(restore_env, ["attach", session_id], session=session, rows=160)
        assert command(env, "pane", "list", "--session", session).count("pane_id=") == 6
        assert sentinel.exists()
        print("session CLI: small terminal rejects recovery before spawning; six panes recover at 80x160")
    finally:
        subprocess.run([yam, "session", "delete", session], env=env,
                       capture_output=True, timeout=15, check=False)

with tempfile.TemporaryDirectory(prefix="yam-quit-", dir="/tmp") as directory:
    old_tmp = Path(directory) / "old"
    new_tmp = Path(directory) / "new"
    old_tmp.mkdir()
    new_tmp.mkdir()
    old_env = environment(directory, old_tmp)
    del old_env["XDG_RUNTIME_DIR"]
    old_env["TMPDIR"] = str(old_tmp)
    new_env = dict(old_env, TMPDIR=str(new_tmp))
    # The fallback is shared by this user's terminals, so use a unique name.
    session = Path(directory).name
    try:
        detach_regression(old_env, ["session", "create", session], session=session, hangup=True)
        original = wait_live(old_env, session)
        listing = command(new_env, "sessions", "list")
        assert any(line.startswith(original["session_id"]) and "detached" in line
                   for line in listing.splitlines()), listing
        reconnected = wait_live(new_env, session)
        assert reconnected == original
        detach_regression(new_env, ["attach", session], session=session)
        print("session CLI: reattach to live daemon after terminal hangup and TMPDIR change passed")
    finally:
        subprocess.run([yam, "session", "delete", session], env=old_env,
                       capture_output=True, timeout=15, check=False)
