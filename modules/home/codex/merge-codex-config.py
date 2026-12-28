import os
import stat
import sys
import tempfile
from collections.abc import MutableMapping
from pathlib import Path


def merge(existing: MutableMapping, managed: MutableMapping) -> None:
    for key, value in managed.items():
        current = existing.get(key)
        if isinstance(current, MutableMapping) and isinstance(value, MutableMapping):
            merge(current, value)
        else:
            existing[key] = value


def atomic_write(target: Path, content: str, *, replace: bool = True) -> None:
    fd, temporary_name = tempfile.mkstemp(dir=target.parent, prefix=".config.toml.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as temporary:
            temporary.write(content)
        os.chmod(temporary_name, stat.S_IRUSR | stat.S_IWUSR)
        if replace:
            os.replace(temporary_name, target)
        else:
            # Publish a complete profile only if absent. Concurrent launches
            # and later settings saved by Codex must never be overwritten.
            try:
                os.link(temporary_name, target)
            except FileExistsError:
                pass
    finally:
        if os.path.exists(temporary_name):
            os.unlink(temporary_name)


def trusted_profile(workspace: Path, requested: str | None) -> str:
    import hashlib
    import tomlkit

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


def yolo(login_check: str, mode: str, *arguments: str) -> None:
    import argparse
    import json
    import runpy
    import subprocess

    end = arguments.index("--") if "--" in arguments else len(arguments)
    options = arguments[:end]
    if options[:1] == ("remote-control",):
        if mode == "host":
            raise ValueError("remote-control requires the agent sandbox")
        if mode != "check":
            daemon = [] if "--no-daemon" in options else ["--no-daemon"]
            os.execvp("codex", ["codex", "remote-control", *daemon, *arguments[1:]])
        return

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
    if daemon_supported and mode != "checked" and not skip_login:
        # Codex can exit successfully after a failed refresh.
        check_login = runpy.run_path(login_check)["check_login"]
        check_login("codex", checks=2 if mode == "check" else 1)
    if mode == "check":
        return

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


def main() -> None:
    if sys.argv[1] == "--yolo":
        yolo(*sys.argv[2:])
        return
    managed_path, target_path = map(Path, sys.argv[1:])
    content = managed_path.read_text()
    original = target_path.read_text() if target_path.exists() else ""
    if original and original != content:
        import tomlkit

        existing = tomlkit.loads(original)
        merge(existing, tomlkit.loads(content))
        content = tomlkit.dumps(existing)
    if original == content and target_path.exists():
        info = target_path.lstat()
        if (stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
                and info.st_uid == os.getuid() and info.st_nlink == 1):
            return
    atomic_write(target_path, content)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        print(f"codex-config: {error}", file=sys.stderr)
        sys.exit(1)
