"""Measure warm sandbox startup in the current workspace."""

import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import re
import runpy
from statistics import median
import subprocess
import sys
import tempfile
import termios
from time import perf_counter, sleep


CLIENTS = ("codex", "claude", "agy", "pi")
ANSI = re.compile(rb"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]")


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
        elif line == b"ready\n" or (version and re.match(rb"(?:codex-cli )?\d+\.\d+\.\d+", line)):
            return perf_counter()
    raise SystemExit(f"No ready response: {' '.join(process.args)} (exit {process.wait()})")


class AgyLoginRequired(RuntimeError):
    pass


def interactive(command, terminal, env=os.environ):
    agy = Path(command[0]).name == "agy-yolo"
    start = perf_counter()
    with closing(terminal(command, env)) as tty:
        waiting = "terminal input mode"
        while perf_counter() - start < 45 and tty.proc.poll() is None:
            tty.pump()
            if waiting == "terminal input mode":
                # Do not mistake terminal echo for an application redraw.
                if b"\x1b[?2004h" not in tty.output or termios.tcgetattr(tty.slave)[3] & termios.ECHO:
                    continue
                waiting = "editor"
            if waiting == "editor":
                # Agy enables bracketed paste on the sign-in screen.
                if agy:
                    screen = ANSI.sub(b"", tty.output).decode(errors="replace")
                    if "Select login method:" in screen:
                        raise AgyLoginRequired("sign-in required; the login menu is open")
                    # The custom status line hides the shortcut and exit hints.
                    if not re.search(r"─{10,}\s*>\s*─{10,}", screen):
                        continue
                tty.output = b""
                tty.send(b"\x1b[200~zzprobe\x1b[201~")
                waiting = "input echo"
            elif b"zzprobe" in ANSI.sub(b"", tty.output):
                break
        else:
            status = "timed out" if tty.proc.returncode is None else f"exit {tty.proc.returncode}"
            raise RuntimeError(f"{status} waiting for {waiting}; check login and onboarding")
        ready = perf_counter()
        # Agy treats Ctrl-U and Ctrl-D in one read as a single input.
        tty.send(b"\x15")
        sleep(0.1)
        tty.output = b""
        shutdown = perf_counter()
        tty.send(b"\x04")
        confirmed = False
        while tty.proc.poll() is None and perf_counter() - shutdown < 10:
            tty.pump(timeout=0.01)
            if not confirmed and ((agy and perf_counter() - shutdown >= 0.2)
                                  or b"ctrl+d" in ANSI.sub(b"", tty.output).lower()):
                shutdown = perf_counter()
                tty.send(b"\x04")
                confirmed = True
        if tty.proc.poll() != 0:
            raise RuntimeError(f"client did not exit cleanly (exit {tty.proc.returncode})")
    return ready - start, perf_counter() - shutdown


def measure(label, run, runs):
    run()  # Warm the filesystem cache.
    ready, shutdown = zip(*(run() for _ in range(runs)))
    print(f"{label:24} {median(ready) * 1000:9.1f} {median(shutdown) * 1000:12.1f}", flush=True)


def measure_interactive(name, command, terminal, runs):
    try:
        measure(f"{name} interactive", lambda: interactive(command, terminal), runs)
    except AgyLoginRequired as error:
        print(f"{name}: {error}. Measuring the editor with a test key instead.", file=sys.stderr)
        env = dict(os.environ, GEMINI_API_KEY="fixture", GOOGLE_GEMINI_BASE_URL="http://127.0.0.1:1")
        fixture = [*command, "--env", "GEMINI_API_KEY", "--env", "GOOGLE_GEMINI_BASE_URL",
                   "--", "--settings", '{"modelProvider":"gemini"}']
        measure("agy-yolo Gemini fixture", lambda: interactive(fixture, terminal, env), runs)


def build(clients, inside):
    root = Path(__file__).resolve().parents[3]
    if inside:
        targets = ["pi-yolo.sandboxPi", "pi-yolo.client"]
    else:
        targets = [f"{client}-yolo" for client in clients]
        if "pi" in clients:
            targets.append("agent-sandbox")
    command = ["nix", "build", "--no-link", "--print-out-paths", "--no-write-lock-file"]
    paths = subprocess.check_output(command + [f"{root}#{target}" for target in targets], text=True)
    bins = {target: Path(path) / "bin" for target, path in zip(targets, paths.splitlines(), strict=True)}
    for target, directory in bins.items():
        print(f"{target}: {directory.parent}", flush=True)
    if inside:
        os.environ["PATH"] = f"{bins['pi-yolo.client']}:{os.environ['PATH']}"
        return {"pi": str(bins["pi-yolo.sandboxPi"] / "pi")}
    return {name: str(directory / name) for name, directory in bins.items()}


def benchmark_client(client, runs, inside, terminal, programs):
    name = "pi" if inside else f"{client}-yolo"
    command = [programs[name]]
    if client == "pi" and not inside:
        sandbox = [programs["agent-sandbox"], "--profile", "pi"]
        probe = ["--", "/bin/sh", "-c", "echo ready"]
        measure("Sandbox, host network", lambda: launch(sandbox + ["--network", "host"] + probe), runs)
        measure("Sandbox, Pi defaults", lambda: launch(sandbox + probe), runs)
        command += ["--auth-provider", "none", "--env", "PI_TIMING", "--"]
    measure(f"{name} --version", lambda: launch(command + ["--version"], version=True), runs)

    if client == "pi":
        command += ["--offline", "--no-session"]
    if terminal:
        try:
            measure_interactive(name, command, terminal, runs)
        except RuntimeError as error:
            print(f"{name}: {error}", file=sys.stderr)

    if client == "pi":
        rpc = command + ["--mode", "rpc"]
        if inside:
            bare = ["pi", *rpc[1:], "--no-extensions"]
            measure("Pi RPC, bare", lambda: launch(bare, rpc=True), runs)
        measure("Pi RPC", lambda: launch(rpc, rpc=True), runs)
        os.environ["PI_TIMING"] = "1"
        launch(rpc, rpc=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=7)
    parser.add_argument("--client", choices=CLIENTS, action="append", help="select a launcher (repeatable)")
    parser.add_argument("--interactive", action="store_true", help="time the interactive prompt; normal startup hooks and login checks apply")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    inside = bool(os.environ.get("PI_SANDBOX_AUTH_FILE"))
    clients = list(dict.fromkeys(args.client or (["pi"] if inside else CLIENTS)))
    if inside and any(client != "pi" for client in clients):
        parser.error("run other launchers from the host")
    try:
        programs = build(clients, inside)
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
    terminal = None
    if args.interactive:
        terminal = runpy.run_path(str(Path(__file__).parent / "tests/yolo/common.py"))["RawTerminal"]
    policy_class = runpy.run_path(str(Path(__file__).with_name("launch.py")))["Policy"]
    print(f"{'Median (ms)':24} {'Ready':>9} {'Shutdown':>12}")
    python = [sys.executable, "-IS", "-c", "print('ready', flush=True)"]
    measure("Python interpreter", lambda: launch(python), args.runs)
    measure("Python workspace policy", lambda: metadata(policy_class), args.runs)
    if inside:
        print("Inside Pi sandbox: excluding launcher and sandbox startup.", flush=True)
    for client in clients:
        benchmark_client(client, args.runs, inside, terminal, programs)
