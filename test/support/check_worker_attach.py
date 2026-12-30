"""Run a selected worker's attach command in a private TTY."""

import contextlib
import fcntl
import os
import pty
import signal
import struct
import subprocess
import sys
import termios
import time


tmux, socket, session, command = sys.argv[1:]


def control(*args):
    return subprocess.check_output(
        [tmux, "-S", socket, "-f", "/dev/null", "-N", *args], text=True, timeout=3
    ).strip()


def drain_terminal():
    with contextlib.suppress(OSError):
        os.read(terminal, 65_536)


pid, terminal = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execl("/bin/sh", "sh", "-c", "exec " + command)

try:
    fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
    os.set_blocking(terminal, False)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        drain_terminal()
        clients = control("list-clients", "-F", "#{client_session} #{client_name} #{client_readonly}")
        if clients:
            actual_session, client, readonly = clients.split()
            assert actual_session == session, (actual_session, session)
            assert readonly == "1", readonly
            control("detach-client", "-t", client)
            break
        time.sleep(0.03)
    else:
        raise AssertionError(f"No client attached to {session}")

    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        drain_terminal()
        stopped, status = os.waitpid(pid, os.WNOHANG)
        if stopped:
            assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, status
            break
        time.sleep(0.03)
    else:
        raise AssertionError("The client stayed attached")
finally:
    os.close(terminal)
    with contextlib.suppress(ChildProcessError, ProcessLookupError):
        if os.waitpid(pid, os.WNOHANG)[0] == 0:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
