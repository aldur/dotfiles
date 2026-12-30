import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

import tomlkit

from codex_config import atomic_write
from yolo_session import check_login, resume


def trusted_profile(workspace: Path, requested: str | None) -> str:
    codex_home = Path(os.environ.get("CODEX_HOME", str(Path.home() / ".codex"))).absolute()
    user_config = codex_home / "config.toml"
    user = tomlkit.loads(user_config.read_text()) if user_config.exists() else {}
    selected = requested or user.get("profile")
    document = (tomlkit.loads((codex_home / f"{selected}.config.toml").read_text())
                if selected else tomlkit.document())
    document.setdefault("projects", {}).setdefault(str(workspace), {})["trust_level"] = "trusted"
    content = tomlkit.dumps(document)
    # Content-addressed profiles let concurrent launches safely share identical
    # settings, while different workspaces/profiles never overwrite each other.
    name = "codex-yolo-" + hashlib.sha256(content.encode()).hexdigest()
    target = codex_home / f"{name}.config.toml"
    codex_home.mkdir(parents=True, exist_ok=True)
    if not target.exists():
        atomic_write(target, content, replace=False)
    return name


def launch(mode: str, *arguments: str) -> None:
    end = arguments.index("--") if "--" in arguments else len(arguments)
    options = arguments[:end]
    if options[:1] == ("remote-control",):
        if mode == "host":
            raise ValueError("remote-control requires the agent sandbox")
        resume()
        daemon = [] if "--no-daemon" in options else ["--no-daemon"]
        os.execvp("codex", ["codex", "remote-control", *daemon, *arguments[1:]])

    # Remove only the profile. Preserve all arguments after the separator.
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("-p", "--profile")
    selected, remaining = parser.parse_known_args(options)
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("-C", "--cd")
    parser.add_argument("-m", "--model")
    parser.add_argument("-i", "--image", nargs="+")
    parser.add_argument("-s", "--sandbox")
    parser.add_argument("-a", "--ask-for-approval")
    for option in ("--add-dir", "--local-provider", "--remote", "--remote-auth-token-env", "--env"):
        parser.add_argument(option)
    parser.add_argument("-c", "--config", action="append")
    parser.add_argument("--enable", action="append")
    parser.add_argument("--disable", action="append")
    parser.add_argument("-h", "--help", "-V", "--version", action="store_true")
    parser.add_argument("subcommand", nargs="?")
    parser.add_argument("action", nargs="?")
    args, _ = parser.parse_known_args(remaining)
    skip_login = args.help or args.subcommand in ("login", "logout", "help", "completion")
    daemon_supported = mode != "host" and b"--no-daemon" in subprocess.check_output(
        ["codex", "--help"], cwd=Path.home()
    )
    if mode == "sandbox":
        if daemon_supported and not skip_login:
            # Codex can exit successfully after a failed refresh. Let it retry once.
            check_login(
                ".codex/.login/auth.json",
                lambda auth: auth.get("tokens"),
                ["codex", "--no-daemon", "app-server", "--print-startup-config"],
                checks=2,
            )
        resume()

    flags = []
    bypass = "--dangerously-bypass-approvals-and-sandbox"
    if bypass not in options and "--yolo" not in options:
        flags.append(bypass)
    if daemon_supported and "--no-daemon" not in options:
        flags.append("--no-daemon")

    # Management commands reject the workspace profile.
    management = ("doctor", "features", "plugin", "migrate-rollouts", "exec-server", "update")
    debug = args.subcommand == "debug" and args.action != "prompt-input"
    if skip_login or args.subcommand in management or debug:
        os.execvp("codex", ["codex", *flags, *arguments])

    workspace = Path(args.cd or os.getcwd()).resolve(strict=True)
    if not workspace.is_dir():
        raise ValueError(f"not a workspace directory: {workspace}")
    if args.subcommand == "app-server":
        # App-server rejects --profile. A CLI override supplies the same trust
        # without creating a profile or changing the shared user settings.
        trust = f'projects.{json.dumps(str(workspace), ensure_ascii=False)}.trust_level="trusted"'
        os.execvp("codex", ["codex", "--config", trust, *flags, *arguments])
    name = trusted_profile(workspace, selected.profile)
    os.execvp("codex", ["codex", "--profile", name, *flags, *remaining, *arguments[end:]])


if __name__ == "__main__":
    try:
        launch(*sys.argv[1:])
    except (OSError, ValueError) as error:
        print(f"codex-yolo: {error}", file=sys.stderr)
        sys.exit(1)
