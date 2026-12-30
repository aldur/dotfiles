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


def main() -> None:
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
