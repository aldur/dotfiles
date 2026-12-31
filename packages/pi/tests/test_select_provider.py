"""Unit tests for packages/pi/select-provider.py."""

import importlib.util
import json
import os
import pty
import select
import subprocess
import sys
import tempfile
from pathlib import Path

script = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("select_provider", script)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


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

# Interactive TTY selection.
with tempfile.TemporaryDirectory(prefix="pi-select-tty-") as tmp:
    stub = make_stub(tmp)
    home = Path(tmp) / "home"
    pi_dir = home / ".pi/agent"
    pi_dir.mkdir(parents=True)
    (pi_dir / "auth.json").write_text(json.dumps(stored), encoding="utf-8")
    env = dict(os.environ, HOME=str(home))
    env.pop("PI_CODING_AGENT_DIR", None)
    env.pop("AGENT_SANDBOX_AUTH_KEYS", None)
    master, slave = pty.openpty()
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
        while b"Provider [" not in prompt:
            ready, _, _ = select.select([master], [], [], 5)
            assert ready, prompt
            prompt += os.read(master, 4096)
        assert b"1) anthropic" in prompt and b"2) google-ai-ultra" in prompt, prompt
        os.write(master, b"2\n")
        stdout = proc.stdout.read().decode("utf-8")
        assert proc.wait(timeout=5) == 0
        assert json.loads(stdout) == {"keys": "google-ai-ultra", "argv": ["run"]}
    finally:
        os.close(master)

# Selection parser edge cases.
assert mod.parse_selection("1,2", ["anthropic", "google-ai-ultra"]) == (["anthropic", "google-ai-ultra"], None)
assert mod.parse_selection("gemini", ["anthropic"]) == (["gemini"], None)
assert mod.parse_selection("0", ["anthropic"]) == (["none"], None)
assert mod.parse_selection("all", ["anthropic"]) == (["all"], None)
assert mod.parse_selection("0,1", ["anthropic"])[0] is None
assert mod.parse_selection("9", ["anthropic"])[0] is None
assert mod.parse_selection("", ["anthropic"])[0] is None

print("passed: pi select-provider unit tests")
