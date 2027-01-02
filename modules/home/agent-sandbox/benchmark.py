"""Measure warm sandbox startup in the current workspace."""

import argparse
import json
import os
from pathlib import Path
import re
import runpy
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter


def metadata(policy_class):
    start = perf_counter()
    policy = policy_class(Path.home(), git_write=False, syd=True)
    try:
        workspace = policy.grant(Path.cwd())
        agent = policy.pi_dir or Path.home() / ".pi/agent"
        policy.metadata([workspace], [], ((agent, agent),))
        ready = perf_counter()
    finally:
        policy.close()
    return ready - start, perf_counter() - ready


def launch(command, *, rpc=False, version=False):
    with tempfile.TemporaryFile() as errors:
        start = perf_counter()
        try:
            with subprocess.Popen(["timeout", "--kill-after=5", "30", *command],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors) as process:
                ready = wait_ready(process, rpc, version)
                process.communicate()
                if process.returncode:
                    raise subprocess.CalledProcessError(process.returncode, command)
                return ready - start, perf_counter() - ready
        finally:
            errors.seek(0)
            message = errors.read().decode(errors="replace")
            # The offline probe deliberately exposes no provider credentials.
            if rpc:
                message = re.sub(r"^Warning: No models available\.[^\n]*\n(?:  /[^\n]+\.md\n)*", "", message, flags=re.M)
            if message.strip():
                print(message.rstrip(), file=sys.stderr)


def wait_ready(process, rpc, version):
    if rpc:
        process.stdin.write(b'{"type":"get_state"}\n')
        process.stdin.flush()
    for line in process.stdout:
        if rpc:
            event = json.loads(line)
            if event.get("command") == "get_state" and event.get("success"):
                return perf_counter()
        elif line == b"ready\n" or (version and re.match(rb"\d+\.\d+\.\d+", line)):
            return perf_counter()
    raise SystemExit(f"No ready response: {' '.join(process.args)} (exit {process.wait()})")


def measure(label, run, runs):
    run()  # Warm the filesystem cache.
    ready, shutdown = zip(*(run() for _ in range(runs)))
    print(f"{label:24} {median(ready) * 1000:9.1f} {median(shutdown) * 1000:12.1f}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=7)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    policy_class = runpy.run_path(str(Path(__file__).with_name("launch.py")))["Policy"]
    print(f"{'Median (ms)':24} {'Ready':>9} {'Shutdown':>12}")
    python = [sys.executable, "-IS", "-c", "print('ready', flush=True)"]
    measure("Python interpreter", lambda: launch(python), args.runs)
    measure("Python workspace policy", lambda: metadata(policy_class), args.runs)
    if os.environ.get("PI_SANDBOX_AUTH_FILE"):
        print("Inside Pi sandbox: excluding launcher and sandbox startup.", flush=True)
        pi = ["pi"]
        extensions = json.loads(os.environ.get("DOTFILES_PI_EXTENSIONS", "[]"))
        flags = [arg for path in extensions for arg in ("-e", path)]
    else:
        sandbox = ["agent-sandbox", "--profile", "pi"]
        probe = ["--", "/bin/sh", "-c", "echo ready"]
        measure("Sandbox, host network", lambda: launch(sandbox + ["--network", "host"] + probe), args.runs)
        measure("Sandbox, Pi defaults", lambda: launch(sandbox + probe), args.runs)
        pi = ["pi-yolo", "--auth-provider", "none", "--env", "PI_TIMING", "--"]
        flags = []  # pi-yolo supplies the packaged extensions with -e.
    measure("Pi --version", lambda: launch(pi + ["--version"], version=True), args.runs)
    rpc = ["--offline", "--mode", "rpc", "--no-session"]
    if flags:
        measure("Pi RPC, bare", lambda: launch(pi + rpc + ["--no-extensions"], rpc=True), args.runs)
    command = pi + flags + rpc
    measure("Pi RPC", lambda: launch(command, rpc=True), args.runs)
    os.environ["PI_TIMING"] = "1"
    launch(command, rpc=True)
