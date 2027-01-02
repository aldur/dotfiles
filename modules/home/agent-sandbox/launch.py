"""Host-side mount policy and lifecycle; the public CLI remains the argc script."""

import argparse
from contextlib import ExitStack, closing, contextmanager
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import resource
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile


BROAD_PATHS = {Path(path) for path in (
    "/", "/home", "/persist", "/tmp", "/var", "/var/tmp", "/run", "/nix",
    "/nix/store", "/etc", "/dev", "/proc", "/sys",
)}
PROJECT_DIRS = (".agents", ".claude", ".codex", ".pi")
DIRECTORIES = (".git", *PROJECT_DIRS)
INSTRUCTION_FILES = ("AGENTS.md", "AGENTS.override.md", "CLAUDE.md", "CLAUDE.local.md")
PROJECT_CONTROLS = (*PROJECT_DIRS, ".mcp.json")
# Only these directories are shared with the host client.
HISTORY = {
    "agy": ("conversations", "brain"),
    "codex": ("sessions", "archived_sessions"),
    "claude": ("sessions", "projects"),
    "pi": ("sessions",),
}
AUTH = {
    "agy": "antigravity-oauth-token",
    "codex": "auth.json",
    "claude": ".credentials.json",
    "pi": "auth.json",
}
PI_DIR_ENV = "PI_CODING_AGENT_DIR"
AUTH_KEYS_ENV = "AGENT_SANDBOX_AUTH_KEYS"
BROWSER = Path("@browser@") if "@browser@" else None
AGENT_STATE = {
    "agy": (".gemini/antigravity-cli",),
    "codex": (".codex",),
    "claude": (".claude", ".claude.json"),
    "pi": (".pi/agent",),
}


def fail(message):
    raise RuntimeError(message)


def within(path, root):
    return path == root or root in path.parents


def identity(path):
    info = path.lstat()
    return [info.st_dev, info.st_ino, stat.S_IFMT(info.st_mode)]


def directory(path):
    """Never follow an entry left by a previous sandbox when creating state."""
    if not path.parent.exists():
        directory(path.parent)
    if path.parent.resolve() != path.parent:
        fail(f"state directory crosses a symlink: {path}")
    path.mkdir(mode=0o700, exist_ok=True)
    if path.is_symlink() or not path.is_dir():
        fail(f"expected a real state directory: {path}")
    return path


@contextmanager
def lock_directory(path, *, wait=False):
    fd = os.open(path, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield fd
    finally:
        os.close(fd)


class Reservations:
    """Short registry locks, shared ownership, inode-checked empty-only cleanup.

    SIGKILL cannot run cleanup; a subsequent launch reaps dead owners. A host
    edit/replacement is left alone.
    """

    def __init__(self):
        self.root = directory(Path(f"/tmp/agent-sandbox-reservations-{os.getuid()}"))
        info = self.root.stat()
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            fail("unsafe reservation registry permissions")
        self.owner = f"{os.getpid()}:{self.start(os.getpid())}"

    @staticmethod
    def start(pid):
        try:
            return Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()[19]
        except (FileNotFoundError, ProcessLookupError):
            # A read after the process exits fails with ESRCH.
            return None

    @contextmanager
    def locked(self):
        fd = os.open(self.root / "lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            registry = self.root / "paths.json"
            records = json.loads(registry.read_text()) if registry.exists() else {}
            try:
                yield records
            finally:
                temporary = self.root / "paths.new"
                temporary.write_text(json.dumps(records))
                temporary.replace(registry)

    def reap(self, records, exiting=False):
        for name, record in list(records.items()):
            record["owners"] = [
                owner for owner in record["owners"]
                if (not exiting or owner != self.owner)
                and self.start(owner.split(":")[0]) == owner.split(":")[1]
            ]
            if record["owners"]:
                continue
            path = Path(record["path"])
            try:
                if identity(path) == record["identity"]:
                    if "created" in record:
                        if path.lstat().st_ctime_ns == record["created"]:
                            path.unlink()
                    else:
                        path.rmdir()
            except OSError:
                # Nonempty entries, renamed parents and host edits are retained.
                pass
            del records[name]

    def scratch(self, resources, prefix="scratch-"):
        # Take the list and lock the new directory in one registry operation.
        # Both tmpfiles and other launchers skip locked directories.
        with self.locked():
            previous = list(self.root.glob(prefix + "*"))
            temp = tempfile.TemporaryDirectory(dir=self.root, prefix=prefix)
            resources.enter_context(lock_directory(temp.name))
            root = Path(resources.enter_context(temp))

        # Let TemporaryDirectory remove read-only trees outside the registry lock.
        with tempfile.TemporaryDirectory(dir=root) as trash:
            for path in previous:
                try:
                    with lock_directory(path) as fd:
                        # Moving a directory changes its parent entry.
                        os.fchmod(fd, 0o700)
                        path.rename(Path(trash) / path.name)
                except (BlockingIOError, FileNotFoundError):
                    continue
        return root

    def prepare(self, paths):
        with self.locked() as records:
            self.reap(records)
            for path in paths:
                parent = path.parent.stat()
                # Bind-mounted /persist aliases must share ownership too.
                key = f"{parent.st_dev}:{parent.st_ino}:{path.name}"
                if not path.exists() and not path.is_symlink():
                    record = {"path": str(path), "owners": []}
                    try:
                        if path.name == ".mcp.json":
                            # Without Syd, a read-only file must reserve this name.
                            with path.open("xb", buffering=0) as config:
                                config.write(b'{"mcpServers":{}}')
                                record["created"] = os.fstat(config.fileno()).st_ctime_ns
                        else:
                            path.mkdir(mode=0o700)
                    except FileExistsError:
                        pass
                    else:
                        records[key] = dict(record, identity=identity(path))
                if key in records and identity(path) == records[key]["identity"]:
                    if self.owner not in records[key]["owners"]:
                        records[key]["owners"].append(self.owner)

    def close(self):
        with self.locked() as records:
            self.reap(records, exiting=True)


def read_credential_file(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
            fail(f"unsafe credential file: {path}")
        data = stream.read(1024 * 1024 + 1)
    if len(data) > 1024 * 1024:
        fail(f"oversized credential file: {path}")
    return data


def read_auth(path):
    data = read_credential_file(path)
    if data is not None and not isinstance(json.loads(data), dict):
        fail(f"invalid credential file: {path}")
    return data


def replace_auth(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete_on_close=False) as out:
        out.write(data)
        out.close()
        Path(out.name).replace(path)


def parse_auth_keys(raw):
    """Parse AGENT_SANDBOX_AUTH_KEYS to '*' or a set of allowed top-level JSON keys."""
    if not raw:
        return set()
    stripped = raw.strip()
    if stripped == "*":
        return "*"
    return {item.strip() for item in stripped.split(",") if item.strip()}


def scoped_credentials(host, auth, name, scratch, resources, allowed):
    host_auth = json.loads(read_auth(auth) or b"{}")
    initial = {key: host_auth[key] for key in allowed if key in host_auth}
    scoped = directory(scratch / f"scoped-{name}")
    scoped_auth = scoped / name
    replace_auth(scoped_auth, json.dumps(initial).encode())
    @resources.callback
    def finish_scoped():
        try:
            updated_raw = read_auth(scoped_auth)
        except (RuntimeError, ValueError, OSError):
            return
        if updated_raw is None:
            return
        updated = json.loads(updated_raw)
        if not isinstance(updated, dict):
            return
        discarded = sorted(key for key in updated if key not in allowed)
        if discarded:
            names = ", ".join(discarded)
            print(
                f"agent-sandbox: discarded credentials for unselected provider(s): {names} "
                "(use `pi-yolo auth login <provider>` or `--auth-provider` to save them)",
                file=sys.stderr,
            )
        if not allowed:
            return
        new_slice = {key: updated[key] for key in allowed if key in updated}
        if new_slice == initial:
            return
        with lock_directory(host, wait=True):
            current = json.loads(read_auth(auth) or b"{}")
            for key in allowed:
                if key in new_slice:
                    current[key] = new_slice[key]
                else:
                    current.pop(key, None)
            replace_auth(auth, json.dumps(current).encode())
    return scoped


def agy_credentials(host, private, resources):
    import uuid
    name = AUTH["agy"]
    unified = name + "-unified"
    marker = unified + "-session"

    def snapshot(root):
        # The empty marker selects the unified token instead of the legacy token.
        flag = read_credential_file(root / marker)
        if flag not in (None, b""):
            fail(f"invalid session marker: {root / marker}")
        return {name: read_auth(root / name), unified: read_auth(root / unified), marker: flag}

    def apply(root, before, after):
        for key, data in after.items():
            if data == before.get(key):
                continue
            if data is None:
                (root / key).unlink(missing_ok=True)
            else:
                replace_auth(root / key, data)

    with lock_directory(host, wait=True):
        token = host / name
        installation = host / "installation_id"
        previous_id = None
        if token.is_symlink() and token.readlink() == Path(".sandbox-login") / name:
            # Migrate the old sandbox once. Prefer an existing host login.
            old = directory(host / ".sandbox-login")
            saved = snapshot(old)
            previous_id = read_credential_file(old / "installation_id")
            if not os.path.lexists(host / unified) and not os.path.lexists(host / marker):
                apply(host, {}, {unified: saved[unified], marker: saved[marker]})
                (old / unified).unlink(missing_ok=True)
                (old / marker).unlink(missing_ok=True)
            if saved[name] in (None, b"{}"):
                token.unlink()
            else:
                replace_auth(token, saved[name])
            (old / name).unlink(missing_ok=True)

        original = snapshot(host)
        identifier = read_credential_file(installation)
        if not identifier:
            identifier = previous_id or str(uuid.uuid4()).encode()
            replace_auth(installation, identifier)

    replace_auth(private / "installation_id", identifier)
    apply(private, {}, original)

    @resources.callback
    def finish():
        updated = snapshot(private)
        if updated == original:
            return
        with lock_directory(host, wait=True):
            # A stale session must not change the token or its selector.
            if snapshot(host) == original:
                apply(host, original, updated)


def credentials(host, private, kind, resources, *, scratch=None, scoped_auth=False):
    if kind == "agy":
        agy_credentials(host, private, resources)
        return None

    name = AUTH[kind]
    path = host / name
    live = directory(host / ".sandbox-login")
    auth = live / name
    link = auth.relative_to(host)
    with lock_directory(host, wait=True):
        if not path.is_symlink() or path.readlink() != link:
            # Import a host sign-in or logout, including a previous sandbox login.
            import hashlib
            data = read_auth(path)
            legacy = host / ".agent-sandbox-auth.json"
            record = json.loads(read_auth(legacy) or b"{}")
            if record.get("origin") == hashlib.sha256(data or b"").hexdigest():
                data = json.dumps(record["auth"]).encode() if record["auth"] is not None else None
            if data is None:
                auth.unlink(missing_ok=True)
            else:
                replace_auth(auth, data)
            with tempfile.TemporaryDirectory(dir=host) as temporary:
                shortcut = Path(temporary) / name
                shortcut.symlink_to(link)
                shortcut.replace(path)
            legacy.unlink(missing_ok=True)

        if kind == "pi":
            if read_auth(auth) is None:
                replace_auth(auth, b"{}")
            if scoped_auth:
                keys = parse_auth_keys(os.environ.get(AUTH_KEYS_ENV))
                if keys != "*":
                    return scoped_credentials(host, auth, name, scratch, resources, keys)
            return live

    target = private / name
    alias = Path(".login") / name
    target.symlink_to(alias)

    @resources.callback
    def finish():
        # Some clients replace or remove the link instead of its target.
        if target.is_symlink() and target.readlink() == alias:
            return
        updated = read_auth(target)
        if updated is None:
            auth.unlink(missing_ok=True)
        else:
            replace_auth(auth, updated)

    return live


class Policy:
    def __init__(self, home, git_write, syd=False):
        self.home = home
        resolved = home.resolve(strict=True)
        self.broad_paths = BROAD_PATHS.union((home, *home.parents, resolved, *resolved.parents))
        self.git_write = git_write
        self.syd = syd
        self.controls = PROJECT_CONTROLS if syd else (*PROJECT_CONTROLS, *INSTRUCTION_FILES)
        self.state_aliases = set()
        self.ancestors = set()
        self.nested = {}
        self.state_roots = [
            (kind, home / name) for kind, names in AGENT_STATE.items() for name in names
        ]
        self.build_store = home / ".cache/nix/agent-sandbox"
        self.state_roots.append(("nix", self.build_store))
        self.state_roots.append(("clients", home / ".local/state/nix/agent-clients"))
        self.pi_dir = None
        if custom := os.environ.get(PI_DIR_ENV):
            # Resolve relative paths before Bubblewrap changes the workspace.
            if custom == "~" or custom.startswith("~/"):
                custom = str(home) + custom[1:]
            self.pi_dir = Path(os.path.abspath(custom))
            self.state_roots.append(("pi", self.pi_dir))
        self.fds = []
        self.shared_sources = set()
        self.direnv_roots = {
            (home / ".local/share/direnv").resolve(),
            (Path(os.environ.get("XDG_DATA_HOME") or home / ".local/share") / "direnv").resolve(),
        }
        self.shared_sources.update(root for root in self.direnv_roots if root.is_dir())
        self.reservations = Reservations()

    def bind(self, source, destination, readonly=True):
        # Pin the source object rather than let bwrap resolve it a second time.
        if source.resolve(strict=True) != source:
            fail(f"mount source changed to a symlink: {source}")
        fd = os.open(source, os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC)
        if stat.S_ISLNK(os.fstat(fd).st_mode):
            os.close(fd)
            fail(f"mount source changed to a symlink: {source}")
        self.fds.append(fd)
        return ["--ro-bind-fd" if readonly else "--bind-fd", str(fd), str(destination)]

    def rootless_docker(self, source):
        uid = os.getuid()
        mounts = self.bind(source, Path(f"/run/user/{uid}/docker.sock"), readonly=False)
        fd = self.fds[-1]
        info = os.fstat(fd)
        if uid == 0 or info.st_uid != uid or not stat.S_ISSOCK(info.st_mode):
            fail("Docker requires a socket owned by the current non-root user")

        # Check the same socket that we mount, even if its path is replaced.
        import http.client
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(2)
            client.connect(f"/proc/self/fd/{fd}")
            credentials = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
            _, peer_uid, _ = struct.unpack("3i", credentials)
            if peer_uid != uid:
                fail("Docker daemon must run as the current non-root user")
            connection = http.client.HTTPConnection("localhost", timeout=2)
            connection.sock = client
            try:
                connection.request("GET", "/info")
                response = connection.getresponse()
                if response.status != 200:
                    fail("cannot verify Docker rootless mode: /info request failed")
                body = response.read(1_048_577)
                if len(body) > 1_048_576:
                    fail("cannot verify Docker rootless mode: /info response too large")
                details = json.loads(body)
                security = details.get("SecurityOptions") if isinstance(details, dict) else None
                if not isinstance(security, list) or "name=rootless" not in security:
                    fail("Docker daemon is not rootless; rootful Docker is not allowed")
            except http.client.HTTPException as error:
                fail(str(error))
            finally:
                connection.close()
        return mounts

    def grant(self, path, *, must_exist=True):
        try:
            source = path.resolve(strict=must_exist)
        except FileNotFoundError:
            fail(f"path does not exist: {path}")
        if path in self.broad_paths or source in self.broad_paths:
            fail(f"refusing broad filesystem grant: {path}")
        if within(source, self.build_store) or within(self.build_store, source):
            fail(f"cannot grant the agent Nix store: {path}")
        return source, path

    def check_state(self, source, destination, profile="", mounted=()):
        for kind, root in self.state_roots:
            if kind == profile:
                continue
            state_root = root.resolve()
            # Bind mounts can name the same state under /persist.
            if root.exists():
                for parent in (source, *source.parents):
                    if parent.exists() and os.path.samefile(parent, root):
                        state_root = parent
                        break
            if not profile and kind in ("codex", "claude") and within(source, state_root / "worktrees"):
                self.state_aliases.add((state_root, root))
                continue
            # A relative Pi directory can be inside the selected workspace.
            if source in state_root.parents and (state_root, root) in mounted:
                continue
            if within(source, state_root) or within(state_root, source):
                fail(f"agent state must use --profile, not a writable grant: {destination}")

    def agent_state(self, kind, override, managed, scratch, resources, key, *, scoped_auth=False):
        relative = AGENT_STATE[kind][0]
        path = override or self.home / relative
        source, _ = self.grant(path, must_exist=False)
        self.check_state(source, path, kind)
        directory(path)
        private = directory(scratch / kind)
        # A read-only profile has a separate mount for atomic login updates.
        login = directory(path / ".sandbox-auth") if os.statvfs(path).f_flag & os.ST_RDONLY else path
        live = credentials(login, private, kind, resources, scratch=scratch, scoped_auth=scoped_auth)
        mounts = self.bind(private, path, readonly=False)
        if live is not None:
            mounts += self.bind(live, path / ".login", readonly=False)
        if kind == "agy":
            projects = directory(login / ".sandbox-state" / key / "projects")
            # Resume reads the project before the CLI can create its default.
            default = projects / "default-cli-project.json"
            with lock_directory(projects, wait=True):
                if not os.path.lexists(default):
                    replace_auth(default, b'{"id":"default-cli-project","name":"CLI Project","projectResources":{}}')
            mounts += self.bind(projects, self.home / ".gemini/config/projects", readonly=False)
        if kind == "pi":
            mounts += self.bind(live / AUTH[kind], path / AUTH[kind], readonly=False)
            models = directory(path / ".sandbox-models")
            mounts += self.bind(models, models, readonly=False)
        if kind == "codex":
            state = directory(login / ".sandbox-state" / key)
            mounts += self.bind(directory(state / "thread-writer-locks"), path / "thread-writer-locks", readonly=False)
            files = {
                "auth.lock": live / "auth.lock",
                "models_cache.json": directory(login / ".sandbox-models") / key,
                "history.jsonl": state / "history.jsonl",
                "session_index.jsonl": state / "session_index.jsonl",
                "session_index.jsonl.lock": state / "session_index.jsonl.lock",
            }
            for name, source in files.items():
                os.close(os.open(source, os.O_CREAT | os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600))
                mounts += self.bind(source, path / name, readonly=False)
                info = os.fstat(self.fds[-1])
                if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
                    fail(f"unsafe Codex state file: {source}")
        if kind == "claude" and managed:
            oauth = json.loads(read_auth(live / AUTH[kind]) or b"{}").get("claudeAiOauth", {})
        if kind == "pi" and not self.git_write:
            mounts += self.bind(directory(scratch / "pi-git"), path / ".git")
        for name in HISTORY[kind]:
            source = directory(path / name / key)
            # Claude uses the workspace key as its project directory.
            mounts += self.bind(source, source if name == "projects" else path / name, readonly=False)

        # Only the Nix generation supplies configuration. Never enumerate
        # an existing user directory to decide which files to trust.
        if managed:
            for entry in (managed / relative).iterdir():
                mounts += self.bind(entry, path / entry.name)
            if kind == "codex" and (managed / ".agents").is_dir():
                mounts += self.bind(managed / ".agents", self.home / ".agents")
            if kind == "claude":
                # Workspace trust and the model cache belong to this launch.
                with open(os.open(managed / ".claude.json", os.O_RDONLY | os.O_NOFOLLOW)) as stream:
                    state = json.load(stream)
                # Without these IDs, Claude lists only its built-in models.
                account = {key: oauth.get(key) for key in ("accountUuid", "organizationUuid")}
                if all(account.values()):
                    state["oauthAccount"] = account
                target = private / ".claude.json"
                target.write_text(json.dumps(state))
                target.chmod(0o600)
        return mounts

    def project_control(self, path):
        # A client worktree can itself be under ~/.codex or ~/.claude.
        for pair in self.state_aliases:
            for state in pair:
                if within(path, state / "worktrees"):
                    path = path.relative_to(state)
        return path.name in self.controls or any(part in PROJECT_DIRS for part in path.parts)

    def metadata(self, writable, readonly, pi_state=()):
        for source, destination in writable:
            self.check_state(source, destination, mounted=pi_state)
        for source, destination in (*writable, *readonly):
            for root, grant in writable:
                if within(destination, grant) and not within(source, root):
                    fail(f"grant crosses a symlink outside {grant}: {destination}")
        # Snapshot caller grants: automatically discovered files must not become
        # authority for further instruction-file symlinks.
        admitted_roots = tuple(root for root, _ in (*writable, *readonly))
        git = () if self.git_write else (".git",)
        metadata_names = {".git", *self.controls}
        pi_roots = {str(root) for root, _ in pi_state}
        protected = set()
        git_dirs = set()
        hardlinks = {}

        def walk_error(error, root):
            # Other processes can remove entries while the walk runs. A
            # removed entry has nothing to protect. The grant root must exist.
            if isinstance(error, FileNotFoundError) and Path(error.filename) != root:
                return
            raise error

        def restriction_walk_error(error, root):
            # The sandbox has the caller's credentials. It cannot reach
            # entries below a directory that the caller cannot search.
            if isinstance(error, PermissionError) and not os.access(error.filename, os.X_OK):
                return
            walk_error(error, root)

        aliases = set()
        scanned = set()
        checked_links = 0

        # A pre-existing hard link in an ordinary writable directory names the
        # same inode as protected metadata. Protect each admitted spelling too.
        # New links across the resulting mount boundary are rejected by Linux.
        # OverlayFS can report different devices for a file and its parent.
        # Compare file identities only when protected files have multiple links.
        linked = set()

        def record_protected(info):
            key = (info.st_dev, info.st_ino)
            aliases.update(hardlinks.get(key, ()))
            if stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
                linked.add(key)

        def scan_protected(root):
            if root.is_dir():
                stack = [str(root)]
                while stack:
                    current = stack.pop()
                    try:
                        entries = os.scandir(current)
                    except OSError as error:
                        restriction_walk_error(error, root)
                        continue
                    with entries:
                        for entry in entries:
                            try:
                                if entry.is_symlink():
                                    continue
                                if entry.is_dir(follow_symlinks=False):
                                    stack.append(entry.path)
                                    continue
                                info = entry.stat(follow_symlinks=False)
                            except FileNotFoundError as error:
                                walk_error(error, root)
                                continue
                            record_protected(info)
            else:
                try:
                    info = os.lstat(root)
                except FileNotFoundError as error:
                    walk_error(error, root)
                    return
                record_protected(info)

        def check_files(source, directory_name, files):
            for name in files:
                path = os.path.join(directory_name, name)
                try:
                    info = os.lstat(path)
                except FileNotFoundError as error:
                    walk_error(error, source)
                    continue
                if (info.st_dev, info.st_ino) in linked:
                    aliases.add(Path(path))

        def git_pointer(path):
            if not path.is_file():
                return
            line = path.read_text().strip()
            if not line.startswith("gitdir: "):
                fail(f"invalid Git directory pointer: {path}")

            def add_directory(directory):
                try:
                    target = directory.resolve(strict=True)
                except FileNotFoundError:
                    # A worktree can outlive its temporary repository.
                    return None
                if not any(within(target, root) for root in admitted_roots):
                    fail(f"Git metadata outside grants: {target} (grant it with --ro)")
                if within(self.home.resolve(), target) or target in (Path("/tmp"), Path("/run"), Path("/persist")):
                    fail(f"refusing broad Git directory pointer: {path}")
                if not target.is_dir() or not (target / "HEAD").is_file():
                    fail(f"invalid external Git directory: {target}")
                git_dirs.add(target)
                return target

            git_dir = add_directory(path.parent / line[8:])
            if git_dir is None:
                return
            common = git_dir / "commondir"
            if common.exists():
                add_directory(git_dir / common.read_text().strip())

        def protect(path, reserve=False):
            if path.is_symlink() or path.resolve().parent != path.parent:
                fail(f"protected metadata crosses a symlink: {path}")
            # Syd protects missing MCP files. A directory here breaks Claude.
            if path.exists() or (reserve and not (self.syd and path.name == ".mcp.json")):
                protected.add(path)
            if path.is_file() and path.stat().st_nlink != 1:
                fail(f"protected metadata has hard links: {path}")
            if path.name == ".git":
                git_pointer(path)

        for source, destination in writable:
            for root in self.direnv_roots:
                if (within(source, root) or within(root, source)
                    or (root.exists() and any(os.path.samefile(parent, root)
                                             for parent in (source, *source.parents)))):
                    fail(f"cannot grant host direnv approvals or caches: {destination}")
            managed = self.reservations.root
            if within(source, managed) or within(managed, source):
                fail(f"cannot grant sandbox lifecycle state: {destination}")
            names = (*git, *self.controls)
            if any(self.project_control(path) for path in (source, destination)):
                protect(source)
                continue
            if not source.is_dir():
                info = source.lstat()
                if stat.S_ISREG(info.st_mode):
                    hardlinks.setdefault((info.st_dev, info.st_ino), set()).add(source)
                if source.name in names:
                    protect(source)
                continue
            for name in names:
                protect(source / name, reserve=True)
            # Local clones can share Git objects. For one writable tree, check
            # their hard links during discovery instead of walking it twice.
            repo = source / ".git"
            if len(writable) == 1 and not self.git_write and repo.is_dir():
                scan_protected(repo)
                scanned.add(repo)
                checked_links = len(linked)
            # Discover existing nested repositories/instructions without following
            # symlinks or descending into the metadata we are about to protect.
            direnv_stats = [root.stat() for root in self.direnv_roots if root.exists()]
            for directory_name, dirs, files in os.walk(
                source, followlinks=False, onerror=lambda error: walk_error(error, source)
            ):
                if directory_name in pi_roots:
                    checked_links = 0
                    dirs.clear()
                    continue
                if checked_links:
                    check_files(source, directory_name, files)
                ordinary = metadata_names.isdisjoint(dirs) and metadata_names.isdisjoint(files)
                if ordinary and not direnv_stats and directory_name != str(source):
                    continue
                try:
                    info = os.stat(directory_name)
                except FileNotFoundError as error:
                    walk_error(error, source)
                    dirs[:] = []
                    continue
                if any(os.path.samestat(info, root) for root in direnv_stats):
                    fail(f"writable grant includes host direnv state: {destination}")
                if ordinary:
                    continue
                parent = Path(directory_name)
                if parent != source and (".git" in dirs or ".git" in files):
                    # The repository mount alone does not pin its ancestors.
                    pinned = parent.parent
                    while pinned != source:
                        self.ancestors.add((pinned, destination / pinned.relative_to(source)))
                        pinned = pinned.parent
                    if parent not in admitted_roots:
                        checked_links = 0
                        self.nested[destination / parent.relative_to(source)] = parent
                        dirs.clear()
                        continue
                for name in names:
                    if name in dirs or name in files:
                        protect(parent / name)
                if ".git" in dirs or ".git" in files:
                    if self.git_write:
                        git_pointer(parent / ".git")
                    if parent != source:
                        for name in self.controls:
                            protect(parent / name, reserve=True)
                dirs[:] = [name for name in dirs if name not in DIRECTORIES]
            # A command launched in a subdirectory still needs the parent's Git
            # metadata and instructions, but not the rest of its working tree.
            for parent in source.parents:
                if parent == self.home or parent == Path("/"):
                    break
                if (parent / ".git").exists():
                    for name in git:
                        protect(parent / name)
                    # Parent instructions must also be read-only through their targets.
                    for name in INSTRUCTION_FILES:
                        path = parent / name
                        if path.is_file():
                            target = path.resolve(strict=True)
                            if target != path and not any(within(target, root) for root in admitted_roots):
                                fail(f"parent instruction symlink target is outside admitted roots: {path}")
                            readonly.append((target, path))
                    if self.git_write:
                        if (parent / ".git").is_file():
                            git_pointer(parent / ".git")
                        else:
                            git_dirs.add((parent / ".git").resolve())
                    break

        self.reservations.prepare(protected)
        # Explicit read-only sources are protected through admitted aliases too.
        restrictions = set(protected) | self.shared_sources | {source for source, _ in readonly}
        if not self.git_write:
            restrictions |= git_dirs
        for root in list(restrictions):
            if root.is_dir():
                for source, _ in writable:
                    if any(os.path.samefile(parent, root) for parent in (source, *source.parents)):
                        restrictions.add(source)
        for root in restrictions.union(self.nested.values()) - scanned:
            scan_protected(root)
        # Repeat only for incomplete walks or links found after discovery.
        if len(linked) > checked_links:
            for source, _ in writable:
                if not source.is_dir():
                    continue
                for directory_name, dirs, files in os.walk(
                    source, followlinks=False, onerror=lambda error: walk_error(error, source)
                ):
                    dirs[:] = [name for name in dirs if name not in DIRECTORIES]
                    check_files(source, directory_name, files)
        restrictions.update(aliases)
        mounts = []
        if self.git_write:
            for source in sorted(git_dirs):
                mounts += self.bind(source, source, readonly=False)
        destinations = set()
        for source in sorted(restrictions, key=lambda path: len(path.parts)):
            targets = {source} if source in protected or source in git_dirs else set()
            # The profile can expose worktree metadata through its state path.
            for root, destination in (*writable, *self.state_aliases):
                if within(source, root):
                    targets.add(destination / source.relative_to(root))
                elif within(root, source):
                    mounts += self.bind(root, destination)
            for target in sorted(targets):
                if target not in destinations:
                    mounts += self.bind(source, target)
                    destinations.add(target)
        for source, destination in readonly:
            if source == destination and destination in destinations:
                continue
            mounts += self.bind(source, destination)
        if not self.syd:
            for path in sorted(self.nested):
                mounts += ["--tmpfs", str(path), "--remount-ro", str(path)]
        return mounts

    def close(self):
        self.reservations.close()
        for fd in self.fds:
            os.close(fd)


class StorePins:
    """Keep O_PATH roots open and registered with the host Nix GC."""

    def __init__(self):
        self.roots = {}
        self.saved = None

    def pin(self, paths, *, skip_missing=False):
        pending = [os.fspath(path) for path in dict.fromkeys(paths) if os.fspath(path) not in self.roots]
        if not pending:
            return set()
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        # Reserve descriptors for the GC socket and service startup.
        needed = len(os.listdir("/proc/self/fd")) + len(pending) + 32
        limit = needed if hard == resource.RLIM_INFINITY else min(needed, hard)
        if soft != resource.RLIM_INFINITY and soft < limit:
            if self.saved is None:
                self.saved = (soft, hard)
            resource.setrlimit(resource.RLIMIT_NOFILE, (limit, hard))
        opened = {}
        try:
            for path in pending:
                try:
                    opened[path] = os.open(path, os.O_PATH | os.O_NOFOLLOW)
                except FileNotFoundError:
                    if not skip_missing:
                        raise
            if not opened:
                return set()
            # A running collector can have finished its scan. Use the same
            # temporary root protocol as LocalStore::addTempRoots in gc.cc.
            with socket.socket(socket.AF_UNIX) as gc:
                try:
                    gc.connect("/nix/var/nix/gc-socket/socket")
                    for path in opened:
                        gc.sendall(os.fsencode(path) + b"\n")
                        reply = gc.recv(1)
                        if not reply:
                            break
                        if reply != b"1":
                            fail("unexpected response from the host garbage collector")
                except (FileNotFoundError, ConnectionRefusedError, BrokenPipeError, ConnectionResetError):
                    # No collector, or it finished during registration.
                    pass
            pinned = set()
            for path, fd in list(opened.items()):
                try:
                    same = os.path.samestat(os.fstat(fd), os.lstat(path))
                except FileNotFoundError:
                    same = False
                if same:
                    self.roots[path] = opened.pop(path)
                    pinned.add(path)
                elif not skip_missing:
                    fail(f"host garbage collection removed {path} during setup")
            return pinned
        finally:
            for fd in opened.values():
                os.close(fd)

    def close(self):
        for fd in self.roots.values():
            os.close(fd)
        self.roots.clear()
        if self.saved is not None:
            resource.setrlimit(resource.RLIMIT_NOFILE, self.saved)
            self.saved = None


@contextmanager
def pin_store_paths(paths):
    # Nix scans /proc/*/fd for roots. Only the supervisor keeps these
    # descriptors. The kernel also closes them on SIGKILL.
    pins = StorePins()
    try:
        pins.pin(paths)
        yield
    finally:
        pins.close()


def serve_browser():
    # The listener is stdin inside the browser sandbox. Chromium uses fd 3
    # and fd 4 for the two directions of its debugging pipe.
    listener = socket.socket(fileno=0)
    signal.signal(signal.SIGCHLD, signal.SIG_IGN)
    while True:
        with listener.accept()[0] as client:
            if os.fork():
                continue
            signal.signal(signal.SIGCHLD, signal.SIG_DFL)
            listener.close()
            os.dup2(client.fileno(), 3)
            os.dup2(3, 4)
            browser = next(BROWSER.glob("chromium*/**/chrome-headless-shell"))
            # A worker can disconnect long before the agent session ends.
            with tempfile.TemporaryDirectory(dir="/profiles") as profile:
                subprocess.run([
                    browser, "--headless", "--remote-debugging-pipe", "--no-first-run",
                    "--disable-background-networking", "--log-level=3",
                    "--disable-blink-features=AutomationControlled",
                    f"--user-data-dir={profile}/data",
                ], pass_fds=(3, 4), stdin=subprocess.DEVNULL, env={"HOME": profile, "TMPDIR": profile})
            return


def browser_sandbox(resources, listener, mounts, scratch, system, store, log):
    # Syd and Chromium cannot supervise the same process tree. Give Chromium
    # only the store, system files and temporary downloads.
    with listener, open("/proc/self/fd/3", "rb") as seccomp:
        command = [
            mounts[0], "--die-with-parent", "--unshare-user", "--unshare-pid",
            "--unshare-ipc", "--unshare-uts", "--cap-drop", "ALL",
            "--seccomp", str(seccomp.fileno()), "--tmpfs", "/", "--dev", "/dev",
            "--proc", "/proc", "--ro-bind", store, "/nix/store",
            "--bind", scratch / "downloads", "/run/playwright-tmp",
            "--tmpfs", "/tmp", "--dir", "/profiles",
            "--setenv", "HOME", "/profiles", "--chdir", "/profiles", *system,
            "--", sys.executable, "-I", "-S", __file__, "--serve-browser",
        ]
        if "--unshare-net" in mounts:
            command.insert(1, "--unshare-net")
        server = resources.enter_context(subprocess.Popen(
            command, env={}, stdin=listener, stdout=subprocess.DEVNULL,
            stderr=log, pass_fds=(seccomp.fileno(),),
        ))
        resources.callback(server.kill)


def serve_nix(ctrl_fd, nix, *args):
    control = socket.socket(fileno=int(ctrl_fd))
    signal.signal(signal.SIGCHLD, signal.SIG_IGN)
    size = struct.calcsize("i")
    space = socket.CMSG_SPACE(size)
    while True:
        msg, ancdata, _, _ = control.recvmsg(1, space)
        if not msg:
            return 0
        for level, kind, data in ancdata:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                client = struct.unpack("i", data[:size])[0]
                try:
                    subprocess.Popen(
                        [nix, "--quiet", *args, "daemon", "--stdio", "--force-untrusted"],
                        stdin=client, stdout=client, stderr=subprocess.DEVNULL,
                    )
                finally:
                    os.close(client)


def _db_signature(source):
    sig = []
    for name in ("db.sqlite", "db.sqlite-wal"):
        try:
            info = os.stat(source / name)
            sig.append((info.st_ino, info.st_size, info.st_mtime_ns))
        except FileNotFoundError:
            sig.append(None)
    return tuple(sig)


def _closure_roots(ids, refs):
    referenced = {ref for referrer, ref in refs if referrer in ids and ref in ids and referrer != ref}
    roots = set(ids) - referenced
    adj = {}
    for referrer, ref in refs:
        if referrer in ids and ref in ids:
            adj.setdefault(referrer, []).append(ref)
    seen = set()
    stack = list(roots)
    while stack:
        node = stack.pop()
        if node in seen:
            continue
        seen.add(node)
        stack.extend(adj.get(node, ()))
    # Break pure reference cycles (e.g. mutually referencing split outputs).
    for node in ids:
        if node in seen:
            continue
        roots.add(node)
        stack = [node]
        while stack:
            cur = stack.pop()
            if cur in seen:
                continue
            seen.add(cur)
            stack.extend(adj.get(cur, ()))
    return roots


class NixDaemon:
    """On-demand untrusted Nix daemon with incremental host DB sync."""

    def __init__(self, resources, options, mounts, root, system, build_store, listener):
        self.resources = resources
        self.options = options
        self.mounts = mounts
        self.root = root
        self.system = system
        self.build_store = build_store
        self.listener = listener
        self.listener.setblocking(False)
        self.control = None
        self.pins = StorePins()
        self.resources.callback(self.pins.close)
        self.source = None
        self.db = None
        self.last_host_id = 0
        self.last_sig = None

    def _start(self):
        # The daemon and agent have separate roots and PID namespaces. Only
        # the daemon can write the overlay. It cannot see the workspace.
        # Nix locks outputs in the shared store across concurrent launches.
        # Only the daemon can use this store. Seeded evaluations stay disposable.
        builder = []
        if not self.options.store_seed:
            builder = ["--bind", directory(self.build_store), "/build-store"]
        if self.options.kvm:
            builder += ["--dev-bind", "/dev/kvm", "/dev/kvm"]
        seed = self.options.store_seed.resolve(strict=True) if self.options.store_seed else Path("/")
        state = directory(self.root / "state")
        self.db = directory(state / "db")
        self.source = seed / "nix/var/nix/db"
        # Take a consistent snapshot, including committed WAL pages.
        import sqlite3
        self.last_sig = _db_signature(self.source)
        uri = (self.source / "db.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=60)) as host:
            with closing(sqlite3.connect(self.db / "db.sqlite", timeout=60)) as local:
                host.backup(local)
                self.last_host_id = local.execute("SELECT COALESCE(MAX(id), 0) FROM ValidPaths").fetchone()[0]
                if not self.options.store_seed:
                    # Nix keeps dependencies of each root. A path that only
                    # refers to itself still needs a root.
                    roots = local.execute("""
                        SELECT path FROM ValidPaths WHERE NOT EXISTS (
                            SELECT 1 FROM Refs WHERE reference = ValidPaths.id
                            AND referrer != reference
                        )
                    """)
                    self.pins.pin(path for path, in roots)
        (self.db / "schema").write_bytes((self.source / "schema").read_bytes())

        host_ctrl, daemon_ctrl = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.control = self.resources.enter_context(host_ctrl)
        # Bubblewrap consumes its filter. Open an independent file description.
        with daemon_ctrl, open("/proc/self/fd/3", "rb") as seccomp:
            command = [
                self.mounts[0], "--die-with-parent", "--unshare-user", "--unshare-pid",
                "--unshare-ipc", "--unshare-uts", "--cap-drop", "ALL",
                "--seccomp", str(seccomp.fileno()), "--tmpfs", "/", "--dev", "/dev",
                "--proc", "/proc", "--tmpfs", "/tmp", "--chdir", "/tmp",
                "--setenv", "HOME", "/tmp", "--symlink", self.options.store_shell, "/bin/sh",
                "--bind", self.root / "store", "/nix/store",
                "--bind", self.root / "state", "/nix/var/nix",
                "--bind", directory(self.root / "logs"), "/nix/var/log/nix",
                "--ro-bind", self.root / "nix.conf", "/etc/nix/nix.conf",
                *self.system, *builder,
                "--", "/bin/sh", "-ec",
                """
                if test -d /build-store; then
                    # Daemon-wide min-free would also collect the private overlay.
                    free_space() {
                        read -r blocks size <<< "$(@coreutils@/bin/stat -f -c '%a %S' /build-store)"
                        free=$((blocks * size))
                    }
                    min_free=$((64 * 1024**3))
                    target_free=$((128 * 1024**3))
                    threshold=$min_free
                    collect() {
                        free_space
                        if (( free < min_free && free < threshold )); then
                            "$1" --quiet --offline store gc --store /build-store --max "$((target_free - free))"
                            # As in Nix autoGC, skip repeated scans if little space changed.
                            free_space
                            threshold=$((free * 97 / 100))
                        fi
                    }
                    collect "$1"
                    (
                        ctrl=$2
                        exec {ctrl}<&-
                        while @coreutils@/bin/sleep 10; do collect "$1"; done
                    ) &
                    # The pinned host shell can have an unsigned local build.
                    "$1" --quiet copy --offline --no-check-sigs --from local --to /build-store "$3"
                    features=$("$1" --offline config show system-features)
                    jobs=$("$1" --offline config show max-jobs)
                    # Check this builder for outputs before fetching build inputs.
                    store=local?root=/build-store
                    export NIX_CONFIG="builders = $store - - $jobs 1 ${features// /,}
extra-substituters = $store&priority=1&trusted=true"
                fi
                exec "$4" -I -S "$5" --serve-nix "$2" "$1" @trustArgs@
                """,
                "agent-nix", self.options.nix, str(daemon_ctrl.fileno()),
                Path(self.options.store_shell).parents[1], sys.executable, __file__,
            ]
            if "--unshare-net" in self.mounts:
                command.insert(1, "--unshare-net")
            daemon = self.resources.enter_context(subprocess.Popen(
                command, env={}, pass_fds=(daemon_ctrl.fileno(), seccomp.fileno()),
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            ))
            self.resources.callback(daemon.terminate)

    def _sync(self):
        # Paths built on the host after the initial snapshot appear in the live
        # overlay lowerdir owned by unmapped UID 0 (nobody). Import them into
        # the local DB before handing off the connection so Nix treats them as
        # valid instead of failing fchmodat2(EPERM) trying to delete them.
        if self.options.store_seed:
            return
        sig = _db_signature(self.source)
        if sig == self.last_sig:
            return
        import sqlite3
        uri = (self.source / "db.sqlite").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=60)) as host:
            max_id = host.execute("SELECT COALESCE(MAX(id), 0) FROM ValidPaths").fetchone()[0]
            if max_id <= self.last_host_id:
                self.last_sig = sig
                return
            rows = host.execute(
                "SELECT id, path, hash, registrationTime, deriver, narSize, ultimate, sigs, ca "
                "FROM ValidPaths WHERE id > ?",
                (self.last_host_id,),
            ).fetchall()
            if not rows:
                self.last_host_id = max_id
                self.last_sig = sig
                return
            raw_refs = host.execute(
                "SELECT r.referrer, p.path FROM Refs r "
                "JOIN ValidPaths p ON p.id = r.reference WHERE r.referrer > ?",
                (self.last_host_id,),
            ).fetchall()
            raw_outputs = host.execute(
                "SELECT drv, id, path FROM DerivationOutputs WHERE drv > ?",
                (self.last_host_id,),
            ).fetchall()

        by_id = {row[0]: row for row in rows}
        id_by_path = {row[1]: row[0] for row in rows}
        refs_by_id = {}
        for referrer, ref_path in raw_refs:
            refs_by_id.setdefault(referrer, []).append(ref_path)
        outputs_by_id = {}
        for drv, out_id, out_path in raw_outputs:
            outputs_by_id.setdefault(drv, []).append((out_id, out_path))

        with closing(sqlite3.connect(self.db / "db.sqlite", timeout=60, isolation_level=None)) as local:
            local.execute("PRAGMA foreign_keys = ON")
            existing = set()
            all_paths = list(id_by_path)
            for i in range(0, len(all_paths), 500):
                chunk = all_paths[i:i + 500]
                existing.update(
                    path for path, in local.execute(
                        f"SELECT path FROM ValidPaths WHERE path IN ({','.join('?' * len(chunk))})",
                        chunk,
                    )
                )
            active = {hid for hid, row in by_id.items() if row[1] not in existing}
            if not active:
                self.last_host_id = max_id
                self.last_sig = sig
                return

            ext_paths = {
                ref_path for hid in active for ref_path in refs_by_id.get(hid, ())
                if id_by_path.get(ref_path) not in active
            }
            ext_ids = {}
            ext_list = list(ext_paths)
            for i in range(0, len(ext_list), 500):
                chunk = ext_list[i:i + 500]
                ext_ids.update(
                    local.execute(
                        f"SELECT path, id FROM ValidPaths WHERE path IN ({','.join('?' * len(chunk))})",
                        chunk,
                    )
                )

            def prune_unreachable():
                changed = True
                while changed:
                    changed = False
                    for hid in list(active):
                        for ref_path in refs_by_id.get(hid, ()):
                            if id_by_path.get(ref_path) in active or ref_path in ext_ids:
                                continue
                            active.remove(hid)
                            changed = True
                            break

            prune_unreachable()

            while active:
                internal_refs = [
                    (hid, id_by_path[ref_path])
                    for hid in active
                    for ref_path in refs_by_id.get(hid, ())
                    if id_by_path.get(ref_path) in active
                ]
                roots = _closure_roots(active, internal_refs)
                self.pins.pin((by_id[hid][1] for hid in roots), skip_missing=True)
                missing = {hid for hid in roots if by_id[hid][1] not in self.pins.roots}
                if not missing:
                    break
                active -= missing
                prune_unreachable()

            if active:
                local.execute("BEGIN IMMEDIATE")
                try:
                    inserted = {}
                    for hid in sorted(active):
                        row = by_id[hid]
                        cur = local.execute(
                            "INSERT OR IGNORE INTO ValidPaths "
                            "(path, hash, registrationTime, deriver, narSize, ultimate, sigs, ca) "
                            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                            row[1:],
                        )
                        if cur.rowcount == 1:
                            inserted[hid] = cur.lastrowid
                    if inserted:
                        local_ids = dict(ext_ids)
                        for hid, lid in inserted.items():
                            local_ids[by_id[hid][1]] = lid
                        unresolved = [
                            ref_path for hid in inserted for ref_path in refs_by_id.get(hid, ())
                            if ref_path not in local_ids
                        ]
                        for i in range(0, len(unresolved), 500):
                            chunk = unresolved[i:i + 500]
                            local_ids.update(
                                local.execute(
                                    f"SELECT path, id FROM ValidPaths WHERE path IN ({','.join('?' * len(chunk))})",
                                    chunk,
                                )
                            )
                        for hid, lid in inserted.items():
                            for ref_path in refs_by_id.get(hid, ()):
                                if ref_path in local_ids:
                                    local.execute(
                                        "INSERT OR IGNORE INTO Refs (referrer, reference) VALUES (?, ?)",
                                        (lid, local_ids[ref_path]),
                                    )
                            for out_id, out_path in outputs_by_id.get(hid, ()):
                                local.execute(
                                    "INSERT OR IGNORE INTO DerivationOutputs (drv, id, path) VALUES (?, ?, ?)",
                                    (lid, out_id, out_path),
                                )
                    local.commit()
                except BaseException:
                    local.rollback()
                    raise

        self.last_host_id = max_id
        self.last_sig = sig

    def accept(self):
        try:
            client, _ = self.listener.accept()
        except BlockingIOError:
            return True
        with client:
            client.setblocking(True)
            if self.control is None:
                self._start()
            else:
                self._sync()
            try:
                self.control.sendmsg(
                    [b"x"],
                    [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("i", client.fileno()))],
                )
            except OSError:
                return False
        return True


def syd_filters(writable, nested, state_aliases):
    def escape(destination):
        # Escape wildcards. Hex encoding prevents Syd variable expansion.
        return re.sub(rb"([\\*?\[])", rb"\\\1", os.fsencode(destination))

    operations = "wpath,cpath,tpath,symlink,mkfifo,net/bind"
    filters = [f"-msandbox/{operations}:on", f"-mdefault/{operations}:allow"]
    if nested:
        # A read-only bind still permits socket connections and FIFO writes.
        filters += ["-msandbox/net/connect:on", "-mdefault/net/connect:allow"]
        rules = dict.fromkeys(nested, "filter")
        for root, alias in state_aliases:
            for source in nested.values():
                if within(source, root):
                    rules[alias / source.relative_to(root)] = "filter"
        for _, path in writable:
            if any(parent in nested for parent in path.parents):
                rules[path] = "allow"
        # Syd uses the last matching rule. Keep metadata restrictions last.
        for path in sorted(rules, key=lambda path: len(path.parts)):
            pattern = escape(path) + b"/***"
            filters.append(f"-m{rules[path]}/net/connect,wpath+{pattern.hex()}")
    filters.append(f"-mfilter/{operations}+/**/.git/***")
    for _, destination in writable:
        root = escape(destination)
        for name in PROJECT_CONTROLS:
            pattern = root + b"/**/" + os.fsencode(name)
            filters.append(f"-mfilter/{operations}+{pattern.hex()}")
    return filters


def network_signal(fd):
    poll = select.poll()
    poll.register(fd, select.POLLIN)
    if not poll.poll(15000):
        fail("private network setup timed out")
    flag = os.read(fd, 1)
    if flag not in (b"H", b"N"):
        fail("private network setup failed")
    return flag


def start_firewall(go_fd, nft, directory):
    # Only the trusted helper needs CAP_NET_ADMIN while the launcher prepares mounts.
    ready, notify = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            os.close(ready)
            flag = network_signal(go_fd)
            subprocess.run([nft, "-f", directory / "rules"], check=True)
            os.write(notify, flag)
        except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
            print(f"agent-sandbox: {error}", file=sys.stderr, flush=True)
        finally:
            # Do not run the launcher's cleanup handlers in the child.
            os._exit(0)
    os.close(notify)
    os.close(go_fd)
    return pid, ready


def main(resources):
    parent = os.getppid()
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", required=True, type=Path)
    parser.add_argument("--agent", action="append", nargs=4, default=[])
    parser.add_argument("--syd", action="store_true")
    parser.add_argument("--git-write", choices=("0", "1"), required=True)
    parser.add_argument("--docker-socket", type=Path)
    parser.add_argument("--system", type=Path, action="append", default=[])
    parser.add_argument("--writable", type=Path, action="append", default=[])
    parser.add_argument("--readonly", type=Path, action="append", default=[])
    parser.add_argument("--hide", type=Path, action="append", default=[])
    parser.add_argument("--empty-file", type=Path)
    parser.add_argument("--hosts", type=Path)
    parser.add_argument("--resolv-conf", type=Path)
    parser.add_argument("--store-seed", type=Path)
    parser.add_argument("--kvm", action="store_true")
    parser.add_argument("--store-shell")
    parser.add_argument("--nix")
    parser.add_argument("--scratch", type=Path)
    parser.add_argument("--net-setup", nargs=4)
    parser.add_argument("--net-ready", type=int)
    options, command = parser.parse_known_args()
    command = command[1:]
    separator = command.index("--")
    mounts, child = command[:separator], command[separator:]
    if options.git_write == "1":
        print("agent-sandbox: WARNING: --git-write permits repository metadata, hooks and configuration writes.", file=sys.stderr)
    policy = Policy(options.home, options.git_write == "1", options.syd)
    resources.callback(policy.close)
    process = None
    stopping = False
    startup = None

    def interrupted(signum, _frame):
        nonlocal stopping
        # A terminal hangup and the parent death signal can arrive separately.
        if stopping:
            return
        if startup is not None and signum != signal.SIGTERM:
            try:
                fcntl.flock(startup, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                # The session received the same terminal signal. Let it finish startup.
                return
        stopping = True
        if process is not None and process.poll() is None:
            process.send_signal(signum)
        raise SystemExit(128 + signum)

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, interrupted)
    try:
        # Keep bwrap's die-with-parent guarantee across this supervisor.
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.prctl(1, signal.SIGTERM, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "cannot set parent death signal")
        if os.getppid() != parent:
            interrupted(signal.SIGTERM, None)
        firewall = None
        if options.net_setup:
            go_fd, nft, net_dir, seccomp_path = options.net_setup
            # Reserve descriptor 3 before creating the firewall pipe.
            go_fd = int(go_fd)
            if go_fd == 3:
                go_fd = os.dup(go_fd)
            fd = os.open(seccomp_path, os.O_RDONLY)
            os.dup2(fd, 3, inheritable=True)
            os.set_inheritable(3, True)
            if fd != 3:
                os.close(fd)
            firewall, options.net_ready = start_firewall(go_fd, nft, Path(net_dir))
            if libc.prctl(47, 4, 0, 0, 0) != 0:
                raise OSError(ctypes.get_errno(), "cannot clear ambient capabilities")
        scratch = options.scratch or policy.reservations.scratch(resources)
        if options.store_shell and not options.scratch:
            # Mount the overlay once before the two sandboxes split.
            root = directory(scratch / "nix")
            seed = options.store_seed.resolve(strict=True) if options.store_seed else Path("/")
            sep = sys.argv.index("--", 1)
            reexec = []
            it = iter(sys.argv[1:sep])
            for item in it:
                if item == "--net-setup":
                    for _ in range(4):
                        next(it, None)
                else:
                    reexec.append(item)
            pass_fds = [3]
            if options.net_ready is not None:
                pass_fds.append(options.net_ready)
                reexec += ["--net-ready", str(options.net_ready)]
            reexec += sys.argv[sep:]
            process = subprocess.Popen([
                mounts[0], "--die-with-parent", "--unshare-user", "--dev-bind", "/", "/",
                "--overlay-src", seed / "nix/store", "--overlay",
                directory(root / "upper"), directory(root / "work"), directory(root / "store"),
                "--", sys.executable, "-I", "-S", __file__, "--scratch", scratch, *reexec,
            ], pass_fds=pass_fds)
            if firewall is not None:
                os.close(options.net_ready)
                os.waitpid(firewall, 0)
            result = process.wait()
            # The daemon creates state on the first Nix request. Its store
            # can contain enough read-only files to delay terminal exit.
            if (root / "state").exists():
                root.rename(scratch.with_name(f"store-{scratch.name}"))
            return result

        def private(name, target):
            return policy.bind(directory(scratch / name), target, readonly=False)

        # The home can be under /tmp. Mount it after the temporary directories.
        index = mounts.index("--sandbox-scratch")
        mounts[index:index + 1] = [
            *private("tmp", "/tmp"),
            *private("var-tmp", "/var/tmp"),
            "--perms", "0700", "--tmpfs", str(options.home),
            *private("cache", options.home / ".cache"),
        ]
        writable = [policy.grant(path) for path in dict.fromkeys(options.writable)]
        readonly = [policy.grant(path) for path in dict.fromkeys(options.readonly)]
        if options.store_shell:
            root = directory(scratch / "nix")
            config = root / "nix.conf"
            config.write_text(
                "experimental-features = nix-command flakes\n"
                "build-users-group =\n"
                "require-drop-supplementary-groups = false\n"
                "sandbox = true\n"
                "sandbox-fallback = false\n"
                f"sandbox-paths = /bin/sh={options.store_shell}\n"
                "builders =\n"
                "substituters = https://cache.nixos.org/\n"
                "trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=\n"
                "flake-registry =\n"
                "max-jobs = auto\n"
            )
            index = mounts.index("--sandbox-store")
            listener = resources.enter_context(socket.socket(socket.AF_UNIX))
            listener.bind(str(root / "socket"))
            listener.listen()
            mounts[index:index + 1] = [
                "--ro-bind", str(root / "store"), "/nix/store",
                "--ro-bind", str(root / "socket"), "/run/agent-nix.sock",
                "--ro-bind", str(config), "/etc/nix/nix.conf",
            ]
        grants = []
        pinned = []
        key = None
        if options.agent:
            import hashlib
            key = hashlib.sha256(os.fsencode(writable[0][0])).hexdigest()
        state, pi_mounts = [], []
        pi_state = ()
        selected = set()
        for kind, managed, env, scoped in options.agent:
            if kind not in AGENT_STATE or kind in selected:
                fail(f"unknown or duplicate agent profile: {kind}")
            selected.add(kind)
            override = policy.pi_dir if env == PI_DIR_ENV else None
            if override:
                mounts += ["--setenv", env, str(override)]
            if kind == "claude":
                # Claude creates its OAuth lock in the secure storage directory.
                mounts += ["--setenv", "CLAUDE_CONFIG_DIR", str(options.home / ".claude"),
                           "--setenv", "CLAUDE_SECURESTORAGE_CONFIG_DIR", str(options.home / ".claude/.login"),
                           "--setenv", "CLAUDE_CODE_PROJECT_DIR_NAME", key]
            agent = policy.agent_state(
                kind, override, Path(managed) if managed else None, scratch, resources, key,
                scoped_auth=scoped == "1",
            )
            if kind == "pi":
                path = override or options.home / ".pi/agent"
                mounts += ["--setenv", "PI_SANDBOX_AUTH_FILE", str(path / ".login" / AUTH[kind])]
                pi_state = ((path, path),)
                pi_mounts = agent
            else:
                state += agent
        browser_profiles = selected & {"pi", "claude"}
        services = {}
        if browser_profiles and BROWSER:
            store = scratch / "nix/store" if options.store_shell else Path("/nix/store")
            # Reuse the pinned browser without trusting a writable host cache.
            cached = policy.build_store / BROWSER.relative_to("/")
            if (store / BROWSER.name).is_dir() or (options.store_shell and not options.store_seed and cached.is_dir()):
                for kind in browser_profiles:
                    cache = directory(scratch / kind / "browser" / "@browserKey@")
                    (cache / "browser").symlink_to(BROWSER)
            browser_socket = resources.enter_context(socket.socket(socket.AF_UNIX))
            browser_socket.bind(str(scratch / "browser.sock"))
            browser_socket.listen()
            services[browser_socket.fileno()] = lambda: browser_sandbox(
                resources, browser_socket, mounts, scratch, system, store, log)
            mounts += ["--ro-bind", str(scratch / "browser.sock"), "/run/playwright.sock",
                       "--bind", str(directory(scratch / "downloads")), "/run/playwright-tmp"]
        for source, destination in writable:
            grants.append(policy.bind(source, destination, readonly=False))
            info = os.fstat(policy.fds[-1])
            pinned.append((source, info.st_dev, info.st_ino))
        if options.docker_socket is not None:
            index = mounts.index("--sandbox-docker")
            mounts[index:index + 1] = policy.rootless_docker(options.docker_socket)
        protections = policy.metadata(writable, readonly, pi_state)
        for source, destination in policy.ancestors.difference(writable):
            grants.append(policy.bind(source, destination, readonly=False))
        if options.syd:
            for destination, source in policy.nested.items():
                grants.append(policy.bind(source, destination))
        # A parent bind would hide an earlier child mount.
        grants.sort(key=lambda mount: len(Path(mount[-1]).parts))
        writable_mounts = [arg for mount in grants for arg in mount]
        for source, device, inode in pinned:
            if identity(source)[:2] != [device, inode]:
                fail(f"writable grant changed during setup: {source}")
        index = mounts.index("--sandbox-writable")
        # A Pi directory can be inside the workspace. A Codex or Claude
        # worktree can be inside the agent directory.
        mounts[index:index + 1] = state + writable_mounts + pi_mounts
        # Do not read the generated network files or launch a client before nft succeeds.
        if options.net_ready is not None:
            with os.fdopen(options.net_ready, "rb") as ready:
                if network_signal(ready.fileno()) == b"H":
                    options.hosts = options.resolv_conf.with_name("hosts")
            if firewall is not None:
                os.waitpid(firewall, 0)

        system = []
        resolver = Path("/etc/resolv.conf")
        config = options.resolv_conf
        # An empty resolver makes musl wait for a DNS server on loopback.
        if (config and not config.stat().st_size) or (
            not config and ("--unshare-net" in mounts or resolver not in options.system)
        ):
            config = scratch / "resolv.conf"
            config.write_text("options timeout:0 attempts:1\n")
        network = {Path("/etc/hosts"): options.hosts, resolver: config}
        # In host mode Syd binds musl's DNS socket to loopback. Resolve
        # Codex service names before Syd starts so wildcard binds stay restricted.
        if config is None and options.syd and any(kind == "codex" for kind, *_ in options.agent):
            import runpy
            _, entries = runpy.run_path("@network@")["endpoints"]("@openai@".split())
            if entries:
                hosts = Path("/etc/hosts")
                snapshot = scratch / "hosts"
                original = hosts.read_bytes() if hosts in options.system else b""
                snapshot.write_bytes(original + b"\n" + entries.encode())
                network[hosts] = snapshot
        for path in options.system:
            if network.get(path):
                continue
            source, destination = policy.grant(path)
            # Keep account snapshots available across host rebuilds.
            if path in (Path("/etc/passwd"), Path("/etc/group")):
                snapshot = scratch / path.name
                snapshot.write_bytes(source.read_bytes())
                source = snapshot
            system += ["--ro-bind", str(source), str(destination)]
        for path, source in network.items():
            if source:
                system += ["--ro-bind", str(source), str(path)]
        index = mounts.index("--sandbox-system")
        mounts[index:index + 1] = system
        # --clearenv only clears the command's environment, not Bubblewrap's
        # initial environment exposed by its PID-1 supervisor through /proc.
        # The command's allowed variables are already supplied via --setenv.
        # Hidden paths come after every other mount: none can show them again.
        hides = []
        for path in options.hide:
            hides += ["--tmpfs", str(path)] if path.is_dir() else ["--ro-bind", str(options.empty_file), str(path)]
        if options.syd:
            index = child.index("--sandbox-filters")
            child[index:index + 1] = syd_filters(writable, policy.nested, policy.state_aliases)
        if options.syd and options.store_shell:
            # Nix requests a 60 MiB stack. Syd blocks later limit changes.
            soft, hard = resource.getrlimit(resource.RLIMIT_STACK)
            stack = 60 * 1024 * 1024
            if 0 < soft < stack and (hard == resource.RLIM_INFINITY or hard >= stack):
                resource.setrlimit(resource.RLIMIT_STACK, (stack, hard))
        # Keep Syd diagnostics out of full-screen applications.
        fds = [3, *policy.fds]
        log = None
        if options.syd and sys.stderr.isatty():
            log = resources.enter_context((scratch / "syd.log").open("x+b"))
            mounts += ["--setenv", "SYD_LOG_FD", str(log.fileno())]
            fds.append(log.fileno())
        if not options.store_seed:
            # The host can switch profiles before the first Nix request.
            paths = set(re.findall(r"/nix/store/[0-9a-z]{32}-[a-zA-Z0-9+._?=-]+",
                                   "\0".join(map(str, [*sys.argv, *system]))))
            if browser_profiles and BROWSER:
                paths.add(str(BROWSER))
            resources.enter_context(pin_store_paths(path for path in paths if os.path.lexists(path)))
        process = subprocess.Popen(mounts + protections + hides + child, env={}, pass_fds=fds)
        terminal = {signal.SIGHUP, signal.SIGINT}
        if terminal <= signal.pthread_sigmask(signal.SIG_BLOCK, set()):
            # The private /tmp mount identifies this session across PID namespaces.
            startup = os.open(scratch / "tmp", os.O_DIRECTORY)
            resources.callback(os.close, startup)
            signal.pthread_sigmask(signal.SIG_UNBLOCK, terminal)
        # Start each service on the first connection. The socket queues the request.
        if options.store_shell:
            nix_daemon = NixDaemon(
                resources, options, mounts, root, system, policy.build_store, listener)
            services[listener.fileno()] = nix_daemon.accept
        # A terminal close can send SIGHUP to the session leader alone.
        tty = startup is not None and os.isatty(0)
        if services or tty:
            poll = select.poll()
            if tty:
                poll.register(0, select.POLLHUP)
            for fd in services:
                poll.register(fd, select.POLLIN)
            pidfd = os.pidfd_open(process.pid)
            try:
                poll.register(pidfd, select.POLLIN)
                while services or tty:
                    ready = dict(poll.poll())
                    if pidfd in ready:
                        break
                    if 0 in ready:
                        fcntl.flock(startup, fcntl.LOCK_EX)
                        interrupted(signal.SIGHUP, None)
                    for fd in ready:
                        if not services[fd]():
                            poll.unregister(fd)
                            services.pop(fd)
            finally:
                os.close(pidfd)
        result = process.wait()
        if result and log is not None:
            import shutil
            log.seek(0)
            shutil.copyfileobj(log, sys.stderr.buffer)
        return result if result >= 0 else 128 - result
    finally:
        stopping = True
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--clean-stores"]:
            with ExitStack() as resources:
                Reservations().scratch(resources, prefix="store-scratch-")
            sys.exit(0)
        if sys.argv[1:] == ["--serve-browser"]:
            sys.exit(serve_browser())
        if sys.argv[1:2] == ["--serve-nix"]:
            sys.exit(serve_nix(*sys.argv[2:]))
        with ExitStack() as resources:
            result = main(resources)
        sys.exit(result)
    except (OSError, ValueError, RuntimeError) as error:
        print(f"agent-sandbox: {error}", file=sys.stderr)
        sys.exit(1)
