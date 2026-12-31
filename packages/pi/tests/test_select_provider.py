"""Unit tests for packages/pi/select-provider.py."""

import fcntl
import importlib.machinery
import importlib.util
import json
import os
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

script = Path(sys.argv[1])
loader = importlib.machinery.SourceFileLoader("select_provider", str(script))
spec = importlib.util.spec_from_loader("select_provider", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)


def make_stub(tmp):
    stub = Path(tmp) / "stub-cmd"
    stub.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "print(json.dumps({'keys': os.environ.get('AGENT_SANDBOX_AUTH_KEYS'), 'argv': sys.argv[1:]}))\n",
        encoding="utf-8",
    )
    stub.chmod(0o755)
    return stub


def pack(prepare_args, profiles, client_args, cmd):
    return [
        str(len(prepare_args)), *prepare_args,
        str(len(profiles)), *profiles,
        str(len(client_args)), *client_args,
        *cmd,
    ]


def run_hook(client_args, *, prepare_args=(), profiles=(), auth=None, stale_env=None):
    with tempfile.TemporaryDirectory(prefix="pi-select-provider-") as tmp:
        stub = make_stub(tmp)
        home = Path(tmp) / "home"
        pi_dir = home / ".pi/agent"
        pi_dir.mkdir(parents=True, exist_ok=True)
        if auth is not None:
            (pi_dir / "auth.json").write_text(json.dumps(auth), encoding="utf-8")
        env = dict(os.environ, HOME=str(home))
        env.pop("PI_CODING_AGENT_DIR", None)
        if stale_env is None:
            env.pop("AGENT_SANDBOX_AUTH_KEYS", None)
        else:
            env["AGENT_SANDBOX_AUTH_KEYS"] = stale_env
        return subprocess.run(
            [sys.executable, "-I", str(script), *pack(prepare_args, profiles, client_args, [str(stub), "run"])],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )


def ok(client_args, **kwargs):
    res = run_hook(client_args, **kwargs)
    assert res.returncode == 0, res
    return json.loads(res.stdout)


# Explicit --auth-provider expands aliases and overwrites any stale env value.
assert ok(["--model", "gemini-4-neon"], prepare_args=["--auth-provider", "gemini"], stale_env="*") == {
    "keys": "google,google-ai-ultra,google-vertex",
    "argv": ["run"],
}
assert ok([], prepare_args=["--auth-provider=claude", "--auth-provider", "codex"])["keys"] == "anthropic,openai-codex"
assert ok([], prepare_args=["--auth-provider", "all"])["keys"] == "*"
assert ok([], prepare_args=["--auth-provider", "none"], stale_env="*")["keys"] == ""

# Conflicting --auth-provider or wrong profile fails.
for kwargs in (
    {"prepare_args": ["--auth-provider", "all", "--auth-provider", "gemini"]},
    {"prepare_args": ["--auth-provider", "none", "--auth-provider", "claude"]},
    {"prepare_args": ["--auth-provider", "gemini"], "profiles": ["codex"]},
):
    res = run_hook([], **kwargs)
    assert res.returncode == 1, (kwargs, res)

# Non-pi profile clears stale AGENT_SANDBOX_AUTH_KEYS and passes through.
assert ok([], profiles=["codex"], stale_env="*")["keys"] is None

# Subcommands and metadata flags.
assert ok(["auth", "login"])["keys"] == "*"
assert ok(["auth", "logout", "anthropic"])["keys"] == "*"
for cmd in ("mcp", "browser-prefetch", "install", "remove", "uninstall", "list", "config", "update"):
    assert ok([cmd])["keys"] == "", cmd
for flag in ("-v", "--version", "-h", "--help"):
    assert ok([flag])["keys"] == "", flag

# Model and provider flag inference.
assert ok(["--model", "google-ai-ultra/gemini-4-neon:high"])["keys"] == "google-ai-ultra"
assert ok(["--model=anthropic/claude-opus-4-6"])["keys"] == "anthropic"
assert ok(["--provider", "openai-codex", "--model", "gpt-5.4"])["keys"] == "openai-codex"
assert ok(["--provider=google", "--model=gemini-2.5-pro"])["keys"] == "google"
assert ok(["--models", "anthropic/*,openai-codex/gpt-5.4:high"])["keys"] == "anthropic,openai-codex"
assert ok(["--models", "openai-compatible/*"])["keys"] == "openai-compatible"

# Value-taking flags and -- separator must not leak values as flags.
stored = {"anthropic": {"type": "api_key", "key": "a"}, "google-ai-ultra": {"type": "oauth"}}
res = run_hook(["--system-prompt", "--model", "anthropic/claude"], auth=stored)
assert res.returncode == 1 and "no Pi provider selected" in res.stderr, res
res = run_hook(["-p", "--", "--model", "anthropic/claude"], auth=stored)
assert res.returncode == 1 and "no Pi provider selected" in res.stderr, res

# Empty or missing auth.json defaults to empty keys without error.
assert ok([])["keys"] == ""
assert ok([], auth={})["keys"] == ""

# Non-interactive with stored credentials fails with helpful message.
res = run_hook(["--continue"], auth=stored)
assert res.returncode == 1, res
assert "anthropic" in res.stderr and "google-ai-ultra" in res.stderr and "gemini" in res.stderr, res.stderr

# Interactive TTY selection (fzf and fallback text prompt).
def run_tty(keys, *, wait_for=None, extra_env=None):
    with tempfile.TemporaryDirectory(prefix="pi-select-tty-") as tmp:
        stub = make_stub(tmp)
        home = Path(tmp) / "home"
        pi_dir = home / ".pi/agent"
        pi_dir.mkdir(parents=True)
        (pi_dir / "auth.json").write_text(json.dumps(stored), encoding="utf-8")
        env = dict(os.environ, HOME=str(home))
        env.pop("PI_CODING_AGENT_DIR", None)
        env.pop("AGENT_SANDBOX_AUTH_KEYS", None)
        env.pop("FZF_DEFAULT_OPTS", None)
        env.pop("FZF_DEFAULT_OPTS_FILE", None)
        if extra_env:
            env.update(extra_env)
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        try:
            proc = subprocess.Popen(
                [sys.executable, "-I", str(script), *pack([], [], [], [str(stub), "run"])],
                env=env,
                stdin=slave,
                stdout=subprocess.PIPE,
                stderr=slave,
                close_fds=True,
            )
            os.close(slave)
            prompt = b""
            dsr_replied = False
            deadline = time.monotonic() + 5
            while wait_for is not None and wait_for not in prompt:
                remaining = deadline - time.monotonic()
                assert remaining > 0, prompt
                ready, _, _ = select.select([master], [], [], remaining)
                assert ready, prompt
                chunk = os.read(master, 4096)
                prompt += chunk
                if not dsr_replied and b"\x1b[6n" in chunk:
                    os.write(master, b"\x1b[1;1R")
                    dsr_replied = True
            os.write(master, keys)
            stdout = proc.stdout.read().decode("utf-8")
            rc = proc.wait(timeout=5)
            return rc, stdout, prompt
        finally:
            os.close(master)


# Fallback text prompt when fzf is disabled.
rc, stdout, prompt = run_tty(b"2\n", wait_for=b"Provider [", extra_env={"PI_SELECT_PROVIDER_FZF": ""})
assert rc == 0, (rc, stdout, prompt)
assert b"1) anthropic" in prompt and b"2) google-ai-ultra" in prompt, prompt
assert json.loads(stdout) == {"keys": "google-ai-ultra", "argv": ["run"]}

# fzf multi-select: space toggles in place, ctrl-a selects all, ctrl-x selects none, esc cancels.
fzf_bin = mod.find_fzf()
assert mod.DEFAULT_FZF.startswith("@") or fzf_bin, "expected substituted fzf path"
if fzf_bin:
    # Toggle first, move down, toggle second, confirm -> both providers.
    rc, stdout, _ = run_tty(b" \x1b[B \r", wait_for=b"provider>")
    assert rc == 0 and json.loads(stdout) == {"keys": "anthropic,google-ai-ultra", "argv": ["run"]}, (rc, stdout)

    # Toggle first, untoggle first, move down, confirm -> second provider only.
    rc, stdout, _ = run_tty(b"  \x1b[B\r", wait_for=b"provider>")
    assert rc == 0 and json.loads(stdout) == {"keys": "google-ai-ultra", "argv": ["run"]}, (rc, stdout)

    # Ctrl-A selects all, confirm -> all stored providers.
    rc, stdout, _ = run_tty(b"\x01\r", wait_for=b"provider>")
    assert rc == 0 and json.loads(stdout) == {"keys": "anthropic,google-ai-ultra", "argv": ["run"]}, (rc, stdout)

    # Ctrl-X selects none -> empty keys.
    rc, stdout, _ = run_tty(b"\x18", wait_for=b"provider>")
    assert rc == 0 and json.loads(stdout) == {"keys": "", "argv": ["run"]}, (rc, stdout)

    # Esc cancels -> exit 130.
    rc, stdout, _ = run_tty(b"\x1b", wait_for=b"provider>")
    assert rc == 130 and stdout == "", (rc, stdout)

# Selection parser edge cases.
assert mod.parse_selection("1,2", ["anthropic", "google-ai-ultra"]) == (["anthropic", "google-ai-ultra"], None)
assert mod.parse_selection("gemini", ["anthropic"]) == (["gemini"], None)
assert mod.parse_selection("0", ["anthropic"]) == (["none"], None)
assert mod.parse_selection("all", ["anthropic"]) == (["all"], None)
assert mod.parse_selection("0,1", ["anthropic"])[0] is None
assert mod.parse_selection("9", ["anthropic"])[0] is None
assert mod.parse_selection("", ["anthropic"])[0] is None

print("passed: pi select-provider unit tests")
