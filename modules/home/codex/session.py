import json
import os
from pathlib import Path
import sys


def needs_check(auth):
    tokens = auth.get("tokens")
    if tokens and not isinstance(tokens, dict):
        raise ValueError("invalid Codex tokens in auth.json")
    return bool(tokens)


def retry_refresh(auth):
    import base64
    import time

    # Expiry is only a retry hint. Codex validates the token.
    token = auth["tokens"].get("access_token")
    if not isinstance(token, str):
        return True
    try:
        _, payload, _ = token.split(".")
        claims = json.loads(base64.urlsafe_b64decode(payload + "==="))
    except ValueError:
        return True
    expires = claims.get("exp") if isinstance(claims, dict) else None
    return not (isinstance(expires, (int, float)) and expires > time.time() + 300)


def session_options(args):
    # Inspect only the options that affect launch. Pass the original argv to Codex.
    command = directory = None
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--":
            break
        if command is None and not arg.startswith("-"):
            command = i
            if arg == "sandbox":
                # Child arguments can start without a separator.
                i += 1
                break
        elif arg in ("-C", "--cd"):
            i += 1
            if i < len(args):
                directory = args[i]
        elif arg.startswith("--cd="):
            directory = arg[5:]
        elif arg.startswith("-C"):
            directory = arg[2:].removeprefix("=")
        elif arg in ("-i", "--image"):
            while i + 1 < len(args) and not args[i + 1].startswith("-"):
                i += 1
        elif command is None and arg in (
            "-p", "--profile", "-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval",
            "-c", "--config", "--enable", "--disable", "--add-dir", "--local-provider",
            "--remote", "--remote-auth-token-env", "--env",
        ):
            i += 1
        i += 1
    return args[:i], command, directory


def uses_workspace(command, args):
    if command == "debug":
        return args[:1] == ("prompt-input",)
    if command == "app-server":
        tools = ("daemon", "proxy", "generate-ts", "generate-json-schema", "--print-startup-config")
        return not any(arg in tools for arg in args)
    return command not in ("agents", "plugin", "sandbox", "update", "doctor", "features",
                           "migrate-rollouts", "migrate-nfs-db", "exec-server", "mcp",
                           "archive", "unarchive", "delete", "queue")


def launch(mode: str, *arguments: str) -> None:
    if mode == "--update":
        os.chdir(Path.home())
        os.execvp("codex", ["codex", *arguments[1:]])

    from login import check_login, resume

    options, index, directory = session_options(arguments)
    command = options[index] if index is not None else None
    if command == "remote-control":
        if mode == "host":
            raise ValueError("remote-control requires the agent sandbox")
        resume()
        after = index + 1
        daemon = [] if "--no-daemon" in options[after:] else ["--no-daemon"]
        os.execvp("codex", ["codex", *arguments[:after], *daemon, *arguments[after:]])

    info = command in ("help", "completion") or any(a in ("-h", "--help", "-V", "--version") for a in options)
    skip_login = info or command in ("login", "logout")
    if mode == "sandbox" and not skip_login:
        # Codex can exit successfully after a failed refresh. Let it retry once.
        check_login(
            ".codex/.login/auth.json",
            needs_check,
            ["codex", "--no-daemon", "app-server", "--print-startup-config"],
            retry=retry_refresh,
        )
    elif mode == "sandbox":
        resume()

    flags = []
    bypass = "--dangerously-bypass-approvals-and-sandbox"
    if bypass not in options and "--yolo" not in options:
        flags.append(bypass)
    if mode == "sandbox" and not info and "--no-daemon" not in options:
        flags.append("--no-daemon")

    if not skip_login and uses_workspace(command, options[index + 1:] if index is not None else ()):
        workspace = Path(directory or os.getcwd()).resolve(strict=True)
        if not workspace.is_dir():
            raise ValueError(f"not a workspace directory: {workspace}")
        # Codex splits dotted keys even inside quotes. Pass the path in a TOML table.
        key = json.dumps(str(workspace), ensure_ascii=False)
        trust = 'projects={' + key + '={trust_level="trusted"}}'
        flags.extend(["--config", trust])
        if mode == "sandbox" and "--dangerously-bypass-hook-trust" not in options:
            flags.append("--dangerously-bypass-hook-trust")
        # A named profile skips the TUI promotion that selects low effort on startup.
        fresh = command not in ("app-server", "debug", "exec", "e", "review", "resume", "fork")
        if mode == "sandbox" and fresh and not any(
            arg == "--profile" or arg.startswith(("-p", "--profile=")) for arg in options
        ):
            flags.append("--profile=sandbox")
    os.execvp("codex", ["codex", *flags, *arguments])


if __name__ == "__main__":
    try:
        launch(*sys.argv[1:])
    except (OSError, ValueError) as error:
        print(f"codex-yolo: {error}", file=sys.stderr)
        sys.exit(1)
