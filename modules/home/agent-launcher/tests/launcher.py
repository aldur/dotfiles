"""Check argument routing and selected client paths without starting a sandbox."""

import os
from pathlib import Path
import subprocess


def launch(*args, error=None):
    command = [os.environ["launcher"], *args]
    result = subprocess.run(command, capture_output=True, text=True)
    if error:
        assert result.returncode and error in result.stderr, (command, result)
        return
    assert result.returncode == 0, (command, result)
    return result.stdout.split("\0")[:-1]


def sandbox(*args):
    command = launch(*args)
    assert command[0].endswith("/test-sandbox"), command
    return command[1:]


def first_bin():
    command = sandbox()
    assert command[:3] == ["--profile", "probe", "--"], command
    return command[4].removeprefix("PATH=").split(":")[0]


payload = ["help", "two words", "", "--no-sandbox", "--trace", "--", "--help"]
assert launch("--trace", "--no-sandbox", "--", *payload) == ["--trace", "probe", *payload]
assert sandbox(*payload)[-len(payload):] == payload
assert sandbox("--", "update", "--help")[-3:] == ["probe", "update", "--help"]
launch("update", "--help", error="usage:")
assert sandbox("--", "help")[-2:] == ["probe", "help"]
assert sandbox("--model", "x", "--no-sandbox")[-3:] == ["--model", "x", "--no-sandbox"]
assert sandbox("--ro", "-")[:2] == ["--ro", "-"]
assert sandbox("--ro=-notes", "--ro=two words")[:2] == ["--ro=-notes", "--ro=two words"]
launch("--profile", "--no-sandbox", error="requires a value")
launch("--trace", "--trace", error="cannot be used multiple times")
assert sandbox("--network", "host", "--network=private")[:3] == ["--network", "host", "--network=private"]
for arg in ("-h", "--help"):
    result = subprocess.run([os.environ["launcher"], arg], capture_output=True, text=True, check=True)
    assert "--network" in result.stderr + result.stdout
for flag in os.environ["flags"].split():
    if flag not in ("trace", "no-sandbox"):
        launch("--" + flag, "--no-sandbox", error="sandbox options require")
    assert sandbox("--", "--" + flag)[-2:] == ["probe", "--" + flag]
for option in os.environ["options"].split():
    launch("--" + option, error="requires a value")
    assert sandbox("--", "--" + option, "value")[-3:] == ["probe", "--" + option, "value"]
for mode in ("host", "private", "internet"):
    assert sandbox("--network", mode)[:2] == ["--network", mode]
    assert sandbox("--network=" + mode)[0] == "--network=" + mode
    launch("--network", mode, "--no-sandbox", error="sandbox options require")
assert sandbox("--profile", "other", "--profile=probe")[:4] == [
    "--profile", "other", "--profile=probe", "--",
]

link = Path.home() / ".local/state/nix/agent-clients/probe"
link.parent.mkdir(parents=True)
assert first_bin() == os.environ["pinned"] + "/bin"
for key in ("older", "equal", "malformed", "newer"):
    link.symlink_to(os.environ[key])
    expected = key if key == "newer" else "pinned"
    assert first_bin() == os.environ[expected] + "/bin", key
    link.unlink()
