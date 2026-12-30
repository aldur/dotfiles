"""Finish the login check before the terminal can interrupt the client."""

import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


TERMINAL_SIGNALS = {signal.SIGHUP, signal.SIGINT}


def check_login(name, needs_check, command, *, checks=1):
    # Syd resets the signal mask when it starts the session.
    signal.pthread_sigmask(signal.SIG_BLOCK, TERMINAL_SIGNALS)
    # Hold the supervisor off only while this session writes shared state.
    startup = os.open("/tmp", os.O_DIRECTORY)
    try:
        fcntl.flock(startup, fcntl.LOCK_SH)
        _check_login(Path.home() / name, needs_check, command, checks)
    finally:
        os.close(startup)


def _check_login(login, needs_check, command, checks):
    if not login.is_file():
        return
    with login.with_name("startup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not login.is_file() or not needs_check(json.loads(login.read_bytes())):
            return
        deadline = time.monotonic() + 30
        for _ in range(checks):
            try:
                subprocess.run(command, cwd=Path.home(), stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=deadline - time.monotonic())
            except subprocess.TimeoutExpired:
                if not signal.sigpending() & TERMINAL_SIGNALS:
                    raise TimeoutError(f"{command[0]} login check timed out after 30 seconds") from None
                return


def resume():
    pending = signal.sigpending()
    if signal.SIGHUP in pending:
        sys.exit(129)
    if signal.SIGINT in pending:
        sys.exit(0)
    signal.signal(signal.SIGHUP, signal.SIG_DFL)
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, TERMINAL_SIGNALS)
