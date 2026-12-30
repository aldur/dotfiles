"""Finish the login check before the terminal can interrupt the client."""

import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


TIMEOUT = 30
TERMINAL_SIGNALS = {signal.SIGHUP, signal.SIGINT}


def check_login(name, needs_check, command, *, retry=None):
    # Syd resets the signal mask when it starts the session.
    signal.pthread_sigmask(signal.SIG_BLOCK, TERMINAL_SIGNALS)
    # Hold the supervisor off only while this session writes shared state.
    startup = os.open("/tmp", os.O_DIRECTORY)
    try:
        fcntl.flock(startup, fcntl.LOCK_SH)
        _check_login(Path.home() / name, needs_check, command, retry)
    finally:
        os.close(startup)
    resume()


def _check_login(login, needs_check, command, retry=None):
    if not login.is_file():
        return
    with login.with_name("startup.lock").open("a") as lock:
        deadline = time.monotonic() + TIMEOUT
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if signal.sigpending() & TERMINAL_SIGNALS:
                    return
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"Timed out waiting for {lock.name}") from None
                time.sleep(0.1)
        try:
            original = login.read_bytes()
        except FileNotFoundError:
            return
        try:
            auth = json.loads(original)
            if not isinstance(auth, dict):
                raise ValueError
            if not needs_check(auth):
                return
        except (ValueError, TypeError, AttributeError) as error:
            raise ValueError(f"invalid credentials in {login}") from error

        deadline = time.monotonic() + TIMEOUT
        for attempt in range(2):
            try:
                result = subprocess.run(command, cwd=Path.home(), stdin=subprocess.DEVNULL,
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                        timeout=deadline - time.monotonic())
            except subprocess.TimeoutExpired:
                if not signal.sigpending() & TERMINAL_SIGNALS:
                    raise TimeoutError(f"{command[0]} login check timed out after {TIMEOUT} seconds") from None
                return
            if attempt or retry is None or not login.is_file() or login.read_bytes() != original:
                break
            if result.returncode == 0 and not retry(auth):
                break
        if result.returncode:
            print(f"{command[0]} login check exited with status {result.returncode}, "
                  "continuing with the client", file=sys.stderr)


def resume():
    pending = signal.sigpending()
    if signal.SIGHUP in pending:
        sys.exit(129)
    if signal.SIGINT in pending:
        sys.exit(0)
    signal.signal(signal.SIGHUP, signal.SIG_DFL)
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, TERMINAL_SIGNALS)
