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


def yolo(command: list[str], login_check: str | None, *, check_only: bool) -> None:
    import argparse
    import hashlib
    import json
    import tomlkit

    # A named profile can supply trust without changing shared user settings.
    # Remove only the selected profile; forward all other arguments unchanged.
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("-p", "--profile")
    profile, remaining = parser.parse_known_args(command[1:])
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("-C", "--cd")
    parser.add_argument("-m", "--model")
    parser.add_argument("-c", "--config", action="append")
    parser.add_argument("--enable", action="append")
    parser.add_argument("--disable", action="append")
    parser.add_argument("-h", "--help", "-V", "--version", action="store_true")
    parser.add_argument("subcommand", nargs="?")
    args, _ = parser.parse_known_args(remaining)
    if args.help or args.subcommand in ("login", "logout"):
        if check_only:
            return
        os.execvp(command[0], command)

    workspace = Path(args.cd or os.getcwd()).resolve(strict=True)
    if not workspace.is_dir():
        raise ValueError(f"not a workspace directory: {workspace}")
    codex_home = Path(os.environ.get("CODEX_HOME", str(Path.home() / ".codex"))).absolute()
    if login_check:
        import runpy
        check_login = runpy.run_path(login_check)["check_login"]
        # Codex can exit successfully after a failed refresh. Let it retry
        # inside the detached session before the terminal can interrupt it.
        check_login("codex", args.subcommand in (None, "resume", "fork"), checks=2 if check_only else 1)
    if check_only:
        return
    if args.subcommand == "app-server":
        # App-server rejects --profile. A CLI override supplies the same trust
        # without creating a profile or changing the shared user settings.
        trust = f'projects.{json.dumps(str(workspace), ensure_ascii=False)}.trust_level="trusted"'
        os.execvp(command[0], [command[0], "--config", trust, *command[1:]])
    user_config = codex_home / "config.toml"
    user = tomlkit.loads(user_config.read_text()) if user_config.exists() else {}
    selected = profile.profile or user.get("profile")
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
    os.execvp(command[0], [command[0], "--profile", name, *remaining])


def main() -> None:
    if sys.argv[1] in ("--yolo", "--sandboxed-yolo", "--check-login"):
        command = sys.argv[2:]
        login_check = None
        if sys.argv[1] != "--yolo":
            import subprocess

            helper = command.pop(0)
            # Keep the capability check inside the sandbox.
            help_text = subprocess.check_output([command[0], "--help"], cwd=Path.home())
            if b"--no-daemon" in help_text:
                command.insert(2, "--no-daemon")
                login_check = helper
        yolo(command, login_check, check_only=sys.argv[1] == "--check-login")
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
