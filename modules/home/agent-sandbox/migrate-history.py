"""Copy legacy transcripts into the sandbox history for their original workspace."""

import argparse
from collections import Counter
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile


KEY = re.compile("[0-9a-f]{64}")
HEADERS = {"claude": ("user", "assistant"), "codex": ("session_meta",), "pi": ("session",)}


def workspace(stream, agent):
    for line in stream:
        record = json.loads(line)
        if not isinstance(record, dict) or record.get("type") not in HEADERS[agent]:
            continue
        if agent == "codex":
            record = record.get("payload")
        cwd = record.get("cwd") if isinstance(record, dict) else None
        # Never resolve a path supplied by a transcript against the host.
        if isinstance(cwd, str) and cwd.startswith("/") and "\x00" not in cwd and ".." not in Path(cwd).parts:
            return Path(cwd)
        if agent != "claude":
            break
    raise ValueError("no absolute working directory")


def copy(stream, info, root, target, apply):
    # Open each component relative to its parent. Agents can change the destination.
    with ExitStack() as stack:
        parent = None
        for part in (root, *target.parent.parts):
            if apply and parent is not None:
                try:
                    os.mkdir(part, 0o700, dir_fd=parent)
                except FileExistsError:
                    pass
            try:
                parent = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            except FileNotFoundError:
                if apply:
                    raise
                return "would copy"
            stack.callback(os.close, parent)
        try:
            os.stat(target.name, dir_fd=parent, follow_symlinks=False)
            return "exists"
        except FileNotFoundError:
            if not apply:
                return "would copy"
        # Publish only a complete copy. Keep the date for --continue and --last.
        with tempfile.NamedTemporaryFile(dir=f"/proc/self/fd/{parent}") as tmp:
            stream.seek(0)
            shutil.copyfileobj(stream, tmp)
            tmp.flush()
            after = os.fstat(stream.fileno())
            if (info.st_size, info.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
                raise ValueError("source changed during copy")
            os.utime(tmp.fileno(), ns=(info.st_atime_ns, info.st_mtime_ns))
            os.link(tmp.name, target.name, dst_dir_fd=parent, follow_symlinks=False)
        return "copied"


def transcripts(root, agent):
    if not root.exists():
        return
    if root.resolve() != root:
        raise ValueError(f"refusing a linked history directory {root!r}")

    def failed(error):
        raise error

    for folder, dirs, names, fd in os.fwalk(root, onerror=failed):
        relative = Path(folder).relative_to(root)
        parts = relative.parts
        if agent == "claude":
            if len(parts) == 1 and KEY.fullmatch(parts[0]):
                dirs[:] = [d for d in dirs if d.startswith("-")]
                continue
            if not parts:
                # Prefer a scoped copy over an older transcript with the same ID.
                dirs[:] = [d for d in dirs if KEY.fullmatch(d)] + [d for d in dirs if d.startswith("-")]
                continue
            dirs.clear()
        elif agent == "pi":
            if not parts:
                dirs[:] = [d for d in dirs if not KEY.fullmatch(d)]
                continue
            dirs.clear()
        else:
            width = 2 if parts else 4
            dirs[:] = [d for d in dirs if len(parts) < 3 and len(d) == width and d.isdecimal()]
        for name in names:
            if name.endswith(".jsonl") and (agent != "codex" or name.startswith("rollout-")):
                yield fd, relative, name


def migrate(root, agent, selected, apply, counts):
    seen = set()
    for fd, relative, name in transcripts(root, agent):
        try:
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
                    raise ValueError("expected a private regular file")
                cwd = workspace(stream, agent)
                if selected and cwd not in selected:
                    continue
                key = hashlib.sha256(os.fsencode(cwd)).hexdigest()
                if agent == "claude" and len(relative.parts) == 2 and relative.parts[0] != key:
                    raise ValueError("workspace does not match the stored key")
                target = Path(key) / (name if agent == "claude" else relative / name)
                status = "duplicate" if target in seen else copy(stream, info, root, target, apply)
                seen.add(target)
                counts[agent, str(cwd), status] += 1
        except (OSError, ValueError, RecursionError) as error:
            print(f"Skipped {str(root / relative / name)!r} ({str(error)!r})", file=sys.stderr)
            counts[agent, "", "skipped"] += 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="copy files (default is a preview)")
    parser.add_argument("workspaces", type=Path, nargs="*", help="limit the copy to these directories")
    args = parser.parse_args()
    home = Path.home()
    pi = Path(os.environ.get("PI_CODING_AGENT_DIR") or home / ".pi/agent").expanduser().absolute()
    selected = {path.resolve(strict=True) for path in args.workspaces}
    counts = Counter()
    for agent, root in (("claude", home / ".claude/projects"), ("codex", home / ".codex/sessions"),
                        ("codex", home / ".codex/archived_sessions"), ("pi", pi / "sessions")):
        try:
            migrate(root, agent, selected, args.apply, counts)
        except (OSError, ValueError) as error:
            print(f"Skipped {str(root)!r} ({str(error)!r})", file=sys.stderr)
            counts[agent, "", "skipped"] += 1
    if not counts:
        print("No matching legacy transcripts.")
    for (agent, cwd, status), count in sorted(counts.items()):
        print(f"{agent} {cwd!r} {status} {count}")
    return int(any(status == "skipped" for _, _, status in counts))


if __name__ == "__main__":
    sys.exit(main())
