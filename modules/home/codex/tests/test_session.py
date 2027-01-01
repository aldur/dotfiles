"""Check Codex command routing and login checks."""

import base64
from pathlib import Path
import runpy
import sys
import tomllib
from unittest.mock import Mock, patch


session = runpy.run_path(sys.argv[1])
launch = session["launch"]
bypass = "--dangerously-bypass-approvals-and-sandbox"

needs_check = session["needs_check"]
retry = session["retry_refresh"]
assert not needs_check({"OPENAI_API_KEY": "fixture"})
assert needs_check({"tokens": {"refresh_token": "fixture"}})
try:
    needs_check({"tokens": "invalid"})
except ValueError as error:
    assert "auth.json" in str(error)
else:
    raise AssertionError("invalid tokens accepted")

with patch("time.time", return_value=1000):
    for expiry in (1299, 1300, 1301):
        payload = base64.urlsafe_b64encode(f'{{"exp":{expiry}}}'.encode()).decode().rstrip("=")
        assert retry({"tokens": {"access_token": f"e30.{payload}.eA"}}) == (expiry <= 1300)
    for token in (None, "opaque", "a.%.b", "a.e30.b", "a.W10.b"):
        assert retry({"tokens": {"access_token": token}})


def invoke(*args):
    with patch("os.execvp", side_effect=SystemExit) as execute:
        try:
            launch(*args)
        except SystemExit:
            return execute.call_args.args[1][1:]
    raise AssertionError(args)


login = Mock()
with patch.dict(sys.modules, login=login):
    for flags in ([], ["-m", "remote-control"], ["--model=x"], ["-c", "a=1", "--enable", "test"],
                  ["--no-daemon"], ["-i", "a", "b", "--oss"]):
        try:
            invoke("host", *flags, "remote-control", "--help")
        except ValueError as error:
            assert "requires the agent sandbox" in str(error)
        else:
            raise AssertionError(flags)
        args = [*flags, "remote-control", "--no-daemon", "start"]
        assert invoke("sandbox", *flags, "remote-control", "start") == args
        assert invoke("sandbox", *args) == args

    for args in (["--help"], ["--version"], ["help", "login"], ["completion", "fish"]):
        assert invoke("sandbox", *args) == [bypass, *args]
    login.check_login.assert_not_called()
    for args in ([], ["resume", "--last"], ["fork", "--last"], ["--no-daemon", "doctor"]):
        result = invoke("sandbox", *args)
        assert result.count("--no-daemon") == 1, result
        assert result[0] == bypass
    assert login.check_login.call_count == 4

    for args in ([], ["-C", "."], ["initial prompt"]):
        assert "--profile=sandbox" in invoke("sandbox", *args)
        assert "--profile=sandbox" not in invoke("host", *args)
    for args in (["-p", "user"], ["-puser"], ["--profile=user"], ["--profile", "user"],
                 ["resume"], ["exec"], ["app-server"]):
        assert "--profile=sandbox" not in invoke("sandbox", *args)

    with patch("os.chdir") as chdir:
        assert invoke("--update", "host", "update") == ["update"]
        chdir.assert_called_once_with(Path.home())
    assert invoke("host", "update", "--help") == [bypass, "update", "--help"]

    for mode in ("host", "sandbox"):
        daemon = ["--no-daemon"] if mode == "sandbox" else []
        for args in (["doctor"], ["features", "list"], ["plugin", "list"], ["debug", "models"],
                     ["update"], ["exec-server"], ["migrate-rollouts"], ["agents"],
                     ["app-server", "daemon", "status"], ["app-server", "generate-ts"],
                     ["app-server", "--print-startup-config"],
                     ["sandbox", "echo", "-p", "child", "-C", "/missing", "--help", "--yolo", "--no-daemon"],
                     ["sandbox", "--", "echo", "--profile=child"],
                     ["mcp", "add", "echo", "--", "echo", "--profile", "child", "-C", "/missing"]):
            assert invoke(mode, *args) == [bypass, *daemon, *args]

        for args in (["-p", "one", "--profile=two"], ["exec", "-pone", "-p", "two"],
                     ["-p", "user", "exec", "--profile=user"], ["-puser", "resume", "--last"],
                     ["--", "--profile=literal", "-C", "/missing"]):
            result = invoke(mode, *args)
            trust = result[result.index("--config") + 1]
            assert tomllib.loads(trust) == {"projects": {str(Path.cwd()): {"trust_level": "trusted"}}}
            hooks = ["--dangerously-bypass-hook-trust"] if mode == "sandbox" else []
            if mode == "sandbox" and args[0] == "--":
                hooks.append("--profile=sandbox")
            assert result == [bypass, *daemon, "--config", trust, *hooks, *args]

    hook = "--dangerously-bypass-hook-trust"
    assert invoke("sandbox", hook, "exec", "test").count(hook) == 1
