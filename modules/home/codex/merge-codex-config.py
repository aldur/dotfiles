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
    fd, temporary = tempfile.mkstemp(dir=target_path.parent, prefix=".config.toml.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(content)
        os.chmod(temporary, 0o600)
        os.replace(temporary, target_path)
    finally:
        Path(temporary).unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        print(f"codex-config: {error}", file=sys.stderr)
        sys.exit(1)
