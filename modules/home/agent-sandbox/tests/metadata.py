"""Synthetic repository/configuration fixtures; never use real credentials."""
from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
from pathlib import Path
import resource
import runpy
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
from unittest.mock import patch


wrapper = sys.argv[1]
git = "@git@"
DENIED = '''
import errno
from pathlib import Path
def denied(operation):
    try:
        operation()
    except OSError as error:
        assert error.errno in (errno.EROFS, errno.EBUSY, errno.EACCES, errno.EPERM), error
    else:
        raise AssertionError('protected operation succeeded')
'''


def call(args, **kwargs):
    return subprocess.run(args, check=True, capture_output=True, text=True, **kwargs)


def sandbox(workspace, code, *options, check=True):
    result = subprocess.run(
        [wrapper, "--workspace", str(workspace), *options, "--", sys.executable, "-c", DENIED + code],
        capture_output=True, text=True,
    )
    if check and result.returncode:
        raise AssertionError(result.stdout + result.stderr)
    return result


def repository(path):
    call([git, "init", "--quiet", str(path)])
    call([git, "-C", str(path), "config", "user.name", "Fixture"])
    call([git, "-C", str(path), "config", "user.email", "fixture@example.invalid"])
    (path / "file").write_text("original\n")
    call([git, "-C", str(path), "add", "file"])
    call([git, "-C", str(path), "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "fixture"])


def check_network_gate(base):
    # Simulate the network namespace without granting privileges to the test.
    bwrap = base / "bwrap"
    bwrap.write_text('''#!@bash@
set -eu
if [ "$1" = --die-with-parent ]; then
    while [ "$1" != -- ]; do
        case "$1" in
            --overlay-src) echo "overlay $2" ;;
            --info-fd)
                fd=$2
                echo '{"child-pid":'$$'}' >&"$fd"
                exec {fd}>&-
                ;;
        esac
        shift
    done
    shift
    exec "$@"
fi
read -r filter <&3
test "$filter" = seccomp
echo client
''')
    pasta = base / "pasta"
    pasta.write_text('''#!@bash@
while [ "$1" != --pid ]; do shift; done
echo $$ > "$2"
exec sleep 30 </dev/null >/dev/null 2>&1
''')
    nft = base / "nft"
    nft.write_text('''#!@bash@
echo firewall
read -r result
exit "$result"
''')
    for tool in (bwrap, pasta, nft):
        tool.chmod(0o700)
    (base / "filter").write_text("seccomp\n")
    for overlay, success in ((True, True), (True, False), (False, False)):
        command = [sys.executable, "-I", "-S", "@network@", "--pasta", pasta, "--bwrap", bwrap,
                   "--nft", nft, "--seccomp", base / "filter"]
        if overlay:
            command += ["--overlay-launcher", "@launcher@", "--store-seed", base]
        command += ["--", sys.executable, "-I", "-S", "@launcher@", "--home", base, "--git-write", "0",
                    "--store-seed", base]
        if overlay:
            command += ["--store-shell", "@bash@"]
        command += ["--", bwrap, "--sandbox-store", "--sandbox-scratch", "--sandbox-system", "--sandbox-writable", "--"]
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            if overlay:
                assert proc.stdout.readline() == f"overlay {base.resolve()}/nix/store\n".encode()
            assert proc.stdout.readline() == b"firewall\n"
            output, error = proc.communicate(b"0\n" if success else b"1\n", timeout=20)
            if success:
                assert proc.returncode == 0 and output == b"client\n", error
            else:
                assert proc.returncode and not output and b"private network setup failed" in error, error


def check_login(launcher, kind, name, host):
    if kind == "agy":
        return check_agy_login(launcher, host, name)
    login = host / name
    login.write_text('{"account":"first"}')
    legacy = host / ".agent-sandbox-auth.json"
    legacy.write_text(json.dumps({
        "origin": hashlib.sha256(login.read_bytes()).hexdigest(),
        "auth": {"account": "migrated"},
    }))

    @contextmanager
    def session():
        with tempfile.TemporaryDirectory(dir=host) as private, ExitStack() as stack:
            live = launcher["credentials"](host, Path(private), kind, stack)
            yield live / name

    with session() as first:
        assert json.loads(login.read_text()) == {"account": "migrated"}
        assert not legacy.exists()
        with session() as peer:
            assert first.samefile(peer) and first.samefile(login)
            replacement = peer.with_suffix(".tmp")
            replacement.write_text('{"account":"current"}')
            replacement.replace(peer)
        assert json.loads(login.read_text()) == {"account": "current"}
    login.unlink()
    with session() as reopened:
        assert not reopened.exists() or json.loads(reopened.read_text()) == {}


def check_agy_login(launcher, host, name):
    unified = name + "-unified"
    marker = unified + "-session"
    old = host / ".sandbox-login"
    old.mkdir()
    (host / name).symlink_to(Path(old.name) / name)
    (old / "installation_id").write_text("fixture-id")
    (old / unified).write_text('{"token":"recovered"}')
    (old / marker).touch()

    @contextmanager
    def session():
        with tempfile.TemporaryDirectory() as private, ExitStack() as stack:
            root = Path(private)
            assert launcher["credentials"](host, root, "agy", stack) is None
            assert (root / "installation_id").read_text() == "fixture-id"
            yield root

    with session() as stale:
        assert not os.path.lexists(host / name)
        assert not os.path.lexists(stale / name)
        assert (stale / marker).read_bytes() == b""
        assert json.loads((stale / unified).read_text()) == {"token": "recovered"}
        with session() as peer:
            (peer / unified).write_text('{"token":"refreshed"}')
        (stale / marker).unlink()
        (stale / unified).unlink()
    assert json.loads((host / unified).read_text()) == {"token": "refreshed"}
    assert (host / marker).read_bytes() == b""

    with session() as stale:
        with session() as peer:
            (peer / marker).unlink()
            (peer / unified).unlink()
        (stale / unified).write_text('{"token":"expired"}')
    assert not (host / marker).exists() and not (host / unified).exists()

    (host / name).write_text('{"token":"host"}')
    with session() as root:
        assert (root / name).read_bytes() == (host / name).read_bytes()
        assert not (root / unified).exists() and not (root / marker).exists()
        (root / name).unlink()
    assert not os.path.lexists(host / name)


with tempfile.TemporaryDirectory(prefix="metadata-", dir="/home/tester") as temporary:
    base = Path(temporary)
    repo = base / "repo"
    repository(repo)
    for name in (".agents", ".codex", ".claude", ".pi"):
        (repo / name).mkdir()
        (repo / name / "fixture").write_text("original")
    (repo / "AGENTS.md").write_text("fixture instructions")
    sandbox(repo, '''
import subprocess
for name in ('.git',):
    denied(lambda: (Path(name) / 'marker').write_text('changed'))
    denied(lambda: Path(name).rename(name + '-moved'))
# Lazygit ignores local config; the sandbox must not reserve its filename.
assert not Path('.lazygit.yml').exists()
Path('.lazygit.yml').write_text('ordinary project file')
Path('.lazygit.yml').unlink()
for name in ('.agents', '.codex', '.claude', '.pi'):
    denied(lambda: (Path(name) / 'fixture').write_text('project configuration'))
    denied(lambda: Path(name).rename(name + '-moved'))
for name in ('AGENTS.md', 'AGENTS.override.md', 'CLAUDE.md', 'CLAUDE.local.md'):
    Path('instructions.tmp').write_text('changed')
    Path('instructions.tmp').replace(name)
    assert Path(name).read_text() == 'changed'
    if name != 'AGENTS.md':
        Path(name).unlink()
assert not Path('.mcp.json').exists()
denied(lambda: Path('.mcp.json').touch())
denied(lambda: Path('file').rename('.mcp.json'))
Path('file').write_text('edited\\n')
for args in (['status', '--short'], ['diff'], ['log', '-1', '--oneline']):
    subprocess.run([GIT, *args], check=True, capture_output=True)
assert subprocess.run([GIT, 'add', 'file'], capture_output=True).returncode != 0
'''.replace("GIT", repr(git)))
    assert (repo / "file").read_text() == "edited\n"
    assert (repo / "AGENTS.md").read_text() == "changed"
    assert not (repo / "CLAUDE.md").exists()
    assert not (repo / "CLAUDE.local.md").exists()
    assert not (repo / ".mcp.json").exists()
    sandbox(repo, """
import json
assert json.loads(Path('.mcp.json').read_text()) == {'mcpServers': {}}
denied(lambda: Path('.mcp.json').write_text('changed'))
""", "--no-syd")
    assert not (repo / ".mcp.json").exists()
    sandbox(repo, "denied(lambda: Path('AGENTS.md').write_text('changed'))", "--ro", str(repo / "AGENTS.md"))

    (repo / "AGENTS.md").write_text("fixture instructions")
    result = sandbox(repo, "pass", "--git-write", check=False)
    assert result.returncode and "--no-syd" in result.stderr
    extra = repo.parent / "extra[1]$HOME"
    extra.mkdir()
    sandbox(repo, """
import os, socket, subprocess
from pathlib import Path
for root in (Path.cwd(), Path.home() / 'Shared code', Path(EXTRA)):
    new = root / 'new/tree'
    new.mkdir(parents=True)
    file = new / 'source'
    file.write_text('ok')
    for name in ('.agents', '.claude', '.codex', '.pi', '.mcp.json'):
        control = new / name
        denied(control.mkdir)
        denied(control.touch)
        denied(lambda: file.rename(control))
        denied(lambda: control.symlink_to(file))
        assert not control.exists()
    for name in ('AGENTS.md', 'CLAUDE.md'):
        guide = new / name
        guide.write_text('editable')
        guide.unlink()
    git = new / '.git'
    denied(git.mkdir)
    denied(git.touch)
    denied(lambda: file.rename(git))
    denied(lambda: git.symlink_to(file))
    denied(lambda: git.hardlink_to(file))
    denied(lambda: os.mkfifo(git))
    with socket.socket(socket.AF_UNIX) as sock:
        try:
            sock.bind(str(git))
        except OSError as error:
            assert error.errno in (errno.EACCES, errno.EADDRNOTAVAIL), error
        else:
            raise AssertionError('socket at reserved name')
    assert subprocess.run([GIT, 'init', str(new)], capture_output=True).returncode
    assert not git.exists()
    file.unlink()
    new.rename(new.with_name('moved'))
    new.with_name('moved').rmdir()
    (root / 'new').rmdir()
""".replace("GIT", repr(git)).replace("EXTRA", repr(str(extra))), "--profile", "codex", "--rw", str(extra))
    assert not (repo / 'new').exists()
    print("passed: Syd protects nested Git and agent settings in writable grants", flush=True)

    instructions = repo / "docs"
    instructions.mkdir()
    guide = instructions / "guide.md"
    guide.write_text("original instructions")
    for link in (lambda path: path.symlink_to("guide.md"), lambda path: os.link(guide, path)):
        path = instructions / "AGENTS.md"
        link(path)
        result = sandbox(repo, "raise AssertionError('must not run')", "--no-syd", check=False)
        assert result.returncode and ("symlink" in result.stderr or "hard links" in result.stderr)
        path.unlink()
    (instructions / "AGENTS.md").write_text("nested")
    (instructions / ".mcp.json").write_text("{}")
    sandbox(repo, """
for name in ('docs/AGENTS.md', 'docs/.mcp.json'):
    denied(lambda: Path(name).write_text('changed'))
""", "--no-syd", "--rw", str(instructions / "AGENTS.md"))
    result = sandbox(repo, '''
import subprocess
subprocess.run([GIT, 'add', 'file'], check=True)
subprocess.run([GIT, '-c', 'commit.gpgsign=false', 'commit', '--quiet', '-m', 'sandbox edit'], check=True)
denied(lambda: Path('.codex/fixture').write_text('project configuration'))
'''.replace("GIT", repr(git)), "--no-syd", "--git-write")
    assert "WARNING: --git-write" in result.stderr

    sandbox(instructions,
            f"denied(lambda: Path({str(repo / '.claude/fixture')!r}).write_text('changed'))",
            "--rw", str(repo / ".claude/fixture"))
    # Additional grants and resolved aliases cannot override these restrictions.
    os.link(repo / '.claude/fixture', repo / 'settings-alias')
    sandbox(repo, "denied(lambda: Path('settings-alias').write_text('changed'))", "--no-syd", "--git-write")
    (repo / 'settings-alias').unlink()
    sandbox(repo, "denied(lambda: Path('.git/config').write_text('changed'))", "--rw", str(repo / ".git"))
    os.link(repo / '.git/config', repo / 'git-config-alias')
    sandbox(repo, "denied(lambda: Path('git-config-alias').write_text('changed'))")
    (repo / 'git-config-alias').unlink()
    alias = base / "git-alias"
    alias.symlink_to(repo / ".git")
    sandbox(repo, f"denied(lambda: Path({str(alias / 'config')!r}).write_text('changed'))", "--rw", str(alias))
    sandbox(repo, "denied(lambda: Path('.git/config').write_text('changed'))", "--no-syd", "--git-write", "--ro", str(repo / ".git"))

    # Worktrees need both the gitdir target and its common directory to read Git.
    worktree = base / "worktree"
    call([git, "-C", str(repo), "worktree", "add", "--quiet", "--detach", str(worktree)])
    gitdir = Path((worktree / ".git").read_text().strip().removeprefix("gitdir: "))
    result = sandbox(worktree, "raise AssertionError('must not run')", check=False)
    assert result.returncode and 'Git metadata outside grants' in result.stderr
    sandbox(worktree, f'''
import subprocess
subprocess.run([{git!r}, 'status', '--short'], check=True)
subprocess.run([{git!r}, 'log', '-1', '--oneline'], check=True)
denied(lambda: Path('.git').write_text('changed'))
denied(lambda: Path({str(gitdir / 'HEAD')!r}).write_text('changed'))
denied(lambda: Path({str(repo / '.git/config')!r}).write_text('changed'))
''', "--rw", str(repo / ".git/hooks"), "--ro", str(repo / ".git"))
    sandbox(worktree, f"import subprocess; Path('file').write_text('worktree edit'); subprocess.run([{git!r}, 'add', 'file'], check=True)", "--no-syd", "--git-write", "--rw", str(repo / ".git"))

    # Nested repositories and submodules, plus launching below a repository root.
    nested = repo / "deps/nested"
    repository(nested)
    os.link(nested / ".git/config", repo / "alias")
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket(socket.AF_UNIX))
        listener.bind(str(nested / "socket"))
        stack.callback((nested / "socket").unlink)
        listener.listen()
        fifo = nested / "fifo"
        os.mkfifo(fifo)
        stack.callback(fifo.unlink)
        stack.callback(os.close, os.open(fifo, os.O_RDONLY | os.O_NONBLOCK))
        sandbox(repo, """
import os, socket
nested = Path('deps/nested')
assert (nested / 'file').read_text().strip() == 'original'
denied(lambda: (nested / 'file').write_text('changed'))
denied(lambda: (nested / 'new').touch())
denied(lambda: Path('deps').rename('changed'))
denied(lambda: Path('alias').write_text('changed'))
with socket.socket(socket.AF_UNIX) as client:
    assert client.connect_ex(str(nested / 'socket')) == errno.ECONNREFUSED
denied(lambda: os.open(nested / 'fifo', os.O_WRONLY | os.O_NONBLOCK))
""")
        sandbox(repo, """
import os, socket
with socket.socket(socket.AF_UNIX) as client:
    client.connect('deps/nested/socket')
os.close(os.open('deps/nested/fifo', os.O_WRONLY | os.O_NONBLOCK))
""", "--rw", str(nested))
    for options in (("--no-syd",), ("--hide", str(nested))):
        sandbox(repo, "assert not list(Path('deps/nested').iterdir())", *options)
    child = nested / "child"
    child.mkdir()
    sandbox(repo, """
Path('deps/nested/child/new').touch()
denied(lambda: Path('deps/nested/file').touch())
""", "--rw", str(child))
    (child / "new").unlink()
    child.rmdir()
    (repo / "alias").unlink()
    sandbox(repo, '''
import subprocess
denied(lambda: Path('deps/nested/.git/config').write_text('changed'))
denied(lambda: Path('deps/nested/.claude/settings.json').touch())
denied(lambda: Path('deps/nested').rename('deps/replaced'))
denied(lambda: Path('deps').rename('changed'))
assert not subprocess.check_output([GIT, '-C', 'deps/nested', 'status', '--porcelain'])
'''.replace("GIT", repr(git)), "--rw", str(nested))
    assert not (nested / 'AGENTS.md').exists()
    call([git, "-C", str(repo), "-c", "protocol.file.allow=always", "submodule", "add", "--quiet", str(nested), "module"])
    sandbox(repo / "module", f"import subprocess; subprocess.run([{git!r}, 'status', '--short'], check=True); denied(lambda: Path('.git').unlink())", '--ro', str(repo / '.git/modules/module'))
    subdir = repo / "src"
    subdir.mkdir()
    sandbox(subdir, f"import subprocess; subprocess.run([{git!r}, 'log', '-1'], check=True); denied(lambda: Path({str(repo / '.git/config')!r}).write_text('changed')); assert not Path({str(repo / 'file')!r}).exists()")
    sandbox(subdir, f"assert Path({str(repo / 'AGENTS.md')!r}).read_text() == 'fixture instructions'; denied(lambda: Path({str(repo / 'AGENTS.md')!r}).write_text('changed'))")
    sandbox(subdir, f"denied(lambda: Path({str(repo / 'AGENTS.md')!r}).write_text('explicit grant edit'))", "--rw", str(repo / "AGENTS.md"))
    assert (repo / "AGENTS.md").read_text() == "fixture instructions"

    # Parent instructions cannot introduce new grants through symlinks. These
    # fixtures exercise rejection only; no outside file is read by the child.
    instruction_repo = base / "instruction-repo"
    repository(instruction_repo)
    child = instruction_repo / "src"
    child.mkdir()
    allowed = base / "allowed-instructions"
    allowed.mkdir()
    (allowed / "guide.md").write_text("allowed instructions")
    # A lexical prefix is not containment in an admitted directory.
    outside = base / "allowed-instructions-other"
    outside.mkdir()
    (outside / "guide.md").write_text("unrelated fixture")
    for name in ("AGENTS.md", "CLAUDE.md", "CLAUDE.local.md"):
        instruction = instruction_repo / name
        for git_options in ((), ("--no-syd", "--git-write")):
            instruction.symlink_to(outside / "guide.md")
            result = sandbox(child, "raise AssertionError('must not run')",
                             "--ro", str(allowed), *git_options, check=False)
            assert result.returncode != 0 and "outside admitted roots" in result.stderr, result.stderr
            instruction.unlink()
        # Resolving a chain inside a granted directory must still check the
        # final target, not just the first symlink's parent.
        (allowed / "indirect.md").symlink_to(outside / "guide.md")
        instruction.symlink_to(allowed / "indirect.md")
        result = sandbox(child, "raise AssertionError('must not run')", "--ro", str(allowed), check=False)
        assert result.returncode != 0 and "outside admitted roots" in result.stderr, result.stderr
        instruction.unlink()
        (allowed / "indirect.md").unlink()
        # Explicit read-only file and directory grants permit readable aliases.
        instruction.symlink_to(allowed / "guide.md")
        for grant in (allowed, allowed / "guide.md"):
            sandbox(child, f"assert Path({str(instruction)!r}).read_text() == 'allowed instructions'; "
                    f"denied(lambda: Path({str(instruction)!r}).write_text('changed'))",
                    "--ro", str(grant))
        # A writable alias must not change the instructions.
        sandbox(child, f"denied(lambda: Path({str(instruction)!r}).write_text('changed'))",
                "--rw", str(instruction))
        instruction.unlink()
    # An instruction added by discovery is not an original caller grant.
    (instruction_repo / "AGENTS.md").write_text("parent instructions")
    (instruction_repo / "CLAUDE.md").symlink_to("AGENTS.md")
    result = sandbox(child, "raise AssertionError('must not run')", check=False)
    assert result.returncode != 0 and "outside admitted roots" in result.stderr, result.stderr
    (instruction_repo / "CLAUDE.md").unlink()
    (instruction_repo / "AGENTS.md").unlink()
    print("passed: parent instruction symlinks require existing grants", flush=True)

    # Symlinked metadata fails closed instead of protecting only its target.
    empty = base / "empty"
    empty.mkdir()
    (empty / ".git").symlink_to(repo / ".git")
    result = sandbox(empty, "raise AssertionError('must not run')", check=False)
    assert result.returncode != 0 and "crosses a symlink" in result.stderr
    (empty / ".git").unlink()
    (base / "reference-git-pointer").write_text(f"gitdir: {repo / '.git'}\n")
    os.link(base / "reference-git-pointer", empty / ".git")
    result = sandbox(empty, "raise AssertionError('must not run')", check=False)
    assert result.returncode != 0 and "hard links" in result.stderr
    (empty / ".git").unlink()

    check_network_gate(base)
    launcher = runpy.run_path("@launcher@")
    limits = resource.getrlimit(resource.RLIMIT_NOFILE)
    try:
        resource.setrlimit(resource.RLIMIT_NOFILE, (64, limits[1]))
        with tempfile.TemporaryDirectory(dir=base) as store:
            paths = [Path(store) / str(i) for i in range(80)]
            for path in paths:
                path.touch()
            before = len(os.listdir("/proc/self/fd"))
            with launcher["pin_store_paths"](iter(paths)):
                assert len(os.listdir("/proc/self/fd")) == before + len(paths)
            assert len(os.listdir("/proc/self/fd")) == before
            assert resource.getrlimit(resource.RLIMIT_NOFILE) == (64, limits[1])
    finally:
        resource.setrlimit(resource.RLIMIT_NOFILE, limits)

    for kind, name in launcher["AUTH"].items():
        with tempfile.TemporaryDirectory(dir=base) as temporary_home:
            check_login(launcher, kind, name, Path(temporary_home))
        print(f"passed: {kind} shared login", flush=True)

    Policy = launcher["Policy"]
    clone = base / "local-clone"
    (clone / ".git/objects").mkdir(parents=True)
    (clone / "src").mkdir()
    (clone / ".git/objects/pack").touch()
    os.link(clone / ".git/objects/pack", clone / "src/alias")
    reference = base / "protected-file"
    reference.touch()
    os.link(reference, clone / "src/other")
    for extra in ([], [(reference, reference)]):
        policy = Policy(Path.home(), False, True)
        try:
            with patch.object(os, "walk", wraps=os.walk) as walk:
                mounts = policy.metadata([(clone, clone)], extra)
            if not extra:
                assert walk.call_count == 1, walk.call_args_list
            for name in (["alias", "other"] if extra else ["alias"]):
                assert mounts[mounts.index(str(clone / "src" / name)) - 2] == "--ro-bind-fd"
        finally:
            policy.close()

    stale = base / "stale-worktrees"
    external = base / "external"
    external.mkdir()
    (external / "HEAD").write_text("ref: refs/heads/main\n")
    (external / "commondir").write_text("../removed\n")
    for target in (external, base / "removed"):
        worktree = stale / target.name
        worktree.mkdir(parents=True)
        (worktree / ".git").write_text(f"gitdir: {target}\n")
    policy = Policy(Path.home(), False)
    try:
        mounts = policy.metadata([(stale, stale)], [(path, path) for path in (external, stale / "removed", stale / "external")])
        for path in (stale / "removed/.git", stale / "external/.git", external):
            assert mounts[mounts.index(str(path)) - 2] == "--ro-bind-fd"
    finally:
        policy.close()

    # Other processes can remove entries while the launcher scans a grant.
    # Change the tree after the walk lists a directory and before the
    # launcher reads the entries. This removes the timing from the race.
    churn = base / "churn"
    walk = os.walk

    def scan(trigger, change, grant_tree=False):
        if churn.exists():
            shutil.rmtree(churn)
        (churn / "tree/.git").mkdir(parents=True)
        (churn / "tree/file").write_text("")

        def changing_walk(top, *args, **kwargs):
            for entry in walk(top, *args, **kwargs):
                if top == churn and Path(entry[0]) == trigger:
                    change()
                yield entry

        os.walk = changing_walk
        policy = Policy(Path.home(), False)
        try:
            return policy.metadata([(churn, churn)], [(tree, tree)] if grant_tree else [])
        finally:
            os.walk = walk
            policy.close()

    tree = churn / "tree"
    for trigger, change, kept in (
        (churn, lambda: shutil.rmtree(tree), churn / ".git"),
        (tree, lambda: (tree / "file").unlink(), tree / ".git"),
        (tree, lambda: shutil.rmtree(tree), churn / ".git"),
    ):
        assert str(kept) in scan(trigger, change, kept == tree / ".git")
    # A replaced entry and a removed grant still fail closed.
    for trigger, change, error, message in (
        (tree, lambda: (shutil.rmtree(tree / ".git"), (tree / ".git").symlink_to(repo / ".git")),
         RuntimeError, "crosses a symlink"),
        (churn, lambda: shutil.rmtree(churn), FileNotFoundError, repr(str(churn))),
    ):
        try:
            scan(trigger, change, trigger == tree)
        except error as raised:
            assert message in str(raised), raised
        else:
            raise AssertionError("changed grant was accepted")
    print("passed: entries removed during the metadata scan", flush=True)

    # Private mounts share the host temporary filesystem, but no files.
    registry = Path(f"/tmp/agent-sandbox-reservations-{os.getuid()}")
    stale = registry / "scratch-stale"
    (stale / "tmp").mkdir(parents=True)
    (stale / "tmp/old").touch()
    (stale / "tmp").chmod(0o500)
    sandbox(empty, f"""
home = Path.home()
assert home.stat().st_dev != {registry.stat().st_dev}
assert any(line.split()[4] == str(home) and ' - tmpfs ' in line
           for line in Path('/proc/self/mountinfo').read_text().splitlines())
for root in (home / '.cache', Path('/tmp'), Path('/var/tmp')):
    assert root.stat().st_dev == {registry.stat().st_dev}, root
    (root / 'private').mkdir()
    (root / 'private/link').symlink_to('/etc/passwd')
    (root / 'private').chmod(0o500)
""")
    assert not list(registry.glob("scratch-*"))

    # Missing paths are reserved only while an owner is alive. Parallel launches
    # do not remove each other's placeholders or share private config files.
    @contextmanager
    def paused(workspace, setup="", *options):
        program = "import sys\nfrom pathlib import Path\n" + setup + "\nprint('ready', flush=True)\nsys.stdin.read()"
        with subprocess.Popen([wrapper, "--workspace", str(workspace), *options, "--", sys.executable, "-c", program],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as process:
            try:
                assert process.stdout.readline().strip() == "ready", process.stderr.read()
                yield process
            finally:
                if process.poll() is None:
                    process.kill()

    hold = """
(Path.home() / 'private').touch()
(Path.home() / '.cache/private').touch()
"""
    with paused(empty, hold) as first:
        active, = registry.glob("scratch-*")
        sandbox(empty, """
assert not (Path.home() / 'private').exists()
assert not (Path.home() / '.cache/private').exists()
assert not Path('.lazygit.yml').exists()
denied(lambda: (Path('.git') / 'config').write_text('changed'))
""")
        assert (active / "cache/private").is_file()
        assert list(active.rglob("private")) == [active / "cache/private"]
        assert (empty / ".git").is_dir()
        assert not (empty / ".lazygit.yml").exists()
        stdout, stderr = first.communicate()
        assert first.returncode == 0, stdout + stderr
    assert not list(empty.iterdir())
    with paused(empty, hold) as first:
        first.terminate()
        first.communicate()
    # Also reaps reservations if the shell was terminated before its child.
    sandbox(empty, "pass")
    assert not list(empty.iterdir())
    print("passed: repository metadata, aliases, worktrees, submodules, opt-in Git writes and reservation lifecycle", flush=True)

    # Only history and credential changes survive a new launch.
    other = base / "other"
    repository(other)
    for kind in ("codex", "claude"):
        host = Path.home() / f".{kind}"
        auth_name = "auth.json" if kind == "codex" else ".credentials.json"
        for local in ("custom.config.toml", "settings.local.json"):
            (host / local).write_text("unmanaged")
        config = "config.toml" if kind == "codex" else "settings.json"
        sandbox(repo, f'''
import json, sqlite3
root = Path.home() / '.{kind}'
(root / 'sessions').mkdir(exist_ok=True)
(root / 'sessions/thread').write_text('A session')
assert json.loads((root / {auth_name!r}).read_text())['token'] == 'fixture'
assert 'declared' in (root / {config!r}).read_text()
for path in ('skills/managed', 'skills/local', 'plugins/fixture', 'custom.config.toml', 'settings.local.json'):
    assert not (root / path).exists(), path
denied(lambda: (root / 'skills/new').mkdir())
(root / 'future-client-state').write_text('must not persist')
skill = root / 'skills/declared/SKILL.md'
assert skill.read_text().strip() == 'managed'
denied(lambda: skill.write_text('changed'))
temporary = root / 'replacement'
temporary.write_text('{{"token":"refresh"}}')
temporary.replace(root / {auth_name!r})
assert json.loads((root / {auth_name!r}).read_text())['token'] == 'refresh'
denied(lambda: (root / {config!r}).write_text('changed'))
(root / 'hooks').mkdir()
(root / 'hooks/test').touch()
with sqlite3.connect(root / 'fixture.sqlite') as db:
    db.execute('CREATE TABLE IF NOT EXISTS fixture(value TEXT)')
    db.execute("INSERT INTO fixture VALUES ('A')")
assert not (root / 'bin/tool').exists()
''', '--profile', kind)
        assert not (host / 'sessions/thread').exists()
        sandbox(repo, f"assert (Path.home() / '.{kind}/sessions/thread').read_text() == 'A session'", '--profile', kind)
        assert json.loads((host / auth_name).read_text()) == {'token': 'refresh'}
        assert (host / auth_name).stat().st_mode & 0o777 == 0o600
        assert not (host / 'future-client-state').exists()
        sandbox(other, f'''
import json
root = Path.home() / '.{kind}'
assert not (root / 'future-client-state').exists()
assert json.loads((root / {auth_name!r}).read_text())['token'] == 'refresh'
''', '--profile', kind)
        (host / auth_name).write_text('{"token":"renewed-on-host"}')
        sandbox(other, f'''
import json
root = Path.home() / '.{kind}'
assert json.loads((root / {auth_name!r}).read_text())['token'] == 'renewed-on-host'
assert not (root / 'sessions/thread').exists()
assert not (root / 'fixture.sqlite').exists()
assert not (root / 'hooks/test').exists()
''', '--profile', kind)
        for invalid in ("auth.unlink(); auth.symlink_to('/dev/null')", "auth.unlink(); auth.write_text('invalid')"):
            result = sandbox(repo, f"auth = Path.home() / '.{kind}' / {auth_name!r}; {invalid}",
                             '--profile', kind, check=False)
            assert result.returncode != 0, invalid
            assert json.loads((host / auth_name).read_text()) == {'token': 'renewed-on-host'}
        result = sandbox(repo, 'pass', '--profile', kind, '--rw', str(host), check=False)
        assert result.returncode != 0 and 'must use --profile' in result.stderr

    for kind in ('codex', 'claude'):
        state = Path.home() / f'.{kind}'
        managed_worktree = state / 'worktrees' / base.name / 'repo'
        call([git, '-C', str(repo), 'worktree', 'add', '--quiet', '--detach', str(managed_worktree)])
        (managed_worktree / 'src').mkdir()
        for options in ((), ('--profile', kind)):
            for workspace in (managed_worktree, managed_worktree / 'src'):
                sandbox(workspace, f'''
import subprocess
Path('edit').write_text('worktree edit')
subprocess.run([{git!r}, 'status', '--short'], check=True)
subprocess.run([{git!r}, 'log', '-1', '--oneline'], check=True)
denied(lambda: Path({str(managed_worktree / '.git')!r}).write_text('changed'))
denied(lambda: Path({str(repo / '.git/config')!r}).write_text('changed'))
''', '--ro', str(repo / '.git'), *options)
                assert (workspace / 'edit').read_text() == 'worktree edit'
        sandbox(repo, f"Path({str(managed_worktree / 'file')!r}).write_text('explicit grant')",
                '--rw', str(managed_worktree), '--ro', str(repo / '.git'))
        sandbox(managed_worktree, f"import subprocess; subprocess.run([{git!r}, 'add', 'file'], check=True)",
                '--profile', kind, '--no-syd', '--git-write', '--rw', str(repo / '.git'))

        lookalike = state / 'worktrees-other'
        lookalike.mkdir(exist_ok=True)
        config = state / ('config.toml' if kind == 'codex' else 'settings.json')
        state_link = managed_worktree / 'state-link'
        state_link.symlink_to(config)
        for path in (config, lookalike, state_link):
            result = sandbox(repo, 'pass', '--profile', kind, '--rw', str(path), check=False)
            assert result.returncode != 0 and 'must use --profile' in result.stderr, result.stderr
        state_link.unlink()

        alias_state = Path('/persist/home/tester') / f'.{kind}'
        if alias_state.exists():
            result = sandbox(repo, 'pass', '--profile', kind, '--rw', str(alias_state), check=False)
            assert result.returncode != 0 and 'must use --profile' in result.stderr
            alias_worktree = alias_state / managed_worktree.relative_to(state)
            sandbox(alias_worktree, f'''
import subprocess
Path('edit').write_text('alias edit')
subprocess.run([{git!r}, 'status', '--short'], check=True)
denied(lambda: Path('.git').write_text('changed'))
denied(lambda: Path({str(managed_worktree / '.git')!r}).write_text('changed'))
''', '--profile', kind, '--ro', str(repo / '.git'))
            assert (managed_worktree / 'edit').read_text() == 'alias edit'
        print(f'passed: {kind} worktree grants and state boundaries', flush=True)

    other = base / "other-agy"
    other.mkdir()
    agy = Path.home() / ".gemini/antigravity-cli"
    installation = repo / "agy-installation"
    sandbox(repo, """
token = Path.home() / ".gemini/antigravity-cli/antigravity-oauth-token"
assert not token.is_symlink()
token.write_text('{"token": "first"}')
""", "--profile", "agy")
    sandbox(repo, """
root = Path.home() / ".gemini/antigravity-cli"
assert (root / "antigravity-oauth-token").read_text() == '{"token": "first"}'
Path("agy-installation").write_text((root / "installation_id").read_text())
(root / "new-token").write_text('{"token": "fixture"}')
(root / "new-token").replace(root / "antigravity-oauth-token")
(root / "antigravity-oauth-token-unified").write_text('{"token":"unified"}')
(root / "antigravity-oauth-token-unified-session").touch()
(root / "conversations/marker").touch()
(root / "brain/marker").touch()
(root.parent / "config/projects/marker").touch()
(root / "settings.json").touch()
""", "--profile", "agy")
    for workspace in (repo, other):
        sandbox(workspace, f"""
import json
root = Path.home() / ".gemini/antigravity-cli"
assert (root / "installation_id").read_text() == {installation.read_text()!r}
assert json.loads((root / "antigravity-oauth-token").read_text())["token"] == "fixture"
assert json.loads((root / "antigravity-oauth-token-unified").read_text())["token"] == "unified"
assert (root / "antigravity-oauth-token-unified-session").read_bytes() == b""
assert not (root / ".login").exists()
assert not (root / "settings.json").exists()
assert (root.parent / "config/projects/marker").exists() == {workspace == repo}
for name in ("conversations", "brain"):
    assert (root / name / "marker").exists() == {workspace == repo}
""", "--profile", "agy")
    assert json.loads((agy / "antigravity-oauth-token").read_text()) == {"token": "fixture"}
    print("passed: Antigravity login and workspace state", flush=True)

    config = Path.home() / '.claude.json'
    original = config.read_bytes()
    sandbox(repo, '''
import json
config = Path.home() / '.claude/.claude.json'
assert json.loads(config.read_text()) == {'mcpServers': {}, 'declared': True}
temporary = config.with_suffix('.json.tmp')
temporary.write_text('{"fixture":"sandbox"}')
temporary.replace(config)
assert json.loads(config.read_text())['fixture'] == 'sandbox'
''', '--profile', 'claude')
    assert config.read_bytes() == original
    config.unlink()
    sandbox(repo, "assert 'declared' in (Path.home() / '.claude/.claude.json').read_text()", '--profile', 'claude')
    assert not config.exists()
    config.write_bytes(original)

    login = Path.home() / '.claude/.credentials.json'
    previous = login.read_bytes() if login.exists() else None
    account = {'accountUuid': 'fixture-account', 'organizationUuid': 'fixture-organization'}
    login.write_text(json.dumps({'claudeAiOauth': {'accessToken': 'fixture-token', **account}}))
    login.chmod(0o600)
    sandbox(repo, f'''
import json
config = Path.home() / '.claude/.claude.json'
assert json.loads(config.read_text())['oauthAccount'] == {account!r}
assert 'fixture-token' not in config.read_text()
''', '--profile', 'claude')
    with paused(repo, '''
import os
storage = Path(os.environ['CLAUDE_SECURESTORAGE_CONFIG_DIR'])
(storage / '.oauth_refresh.lock').mkdir()
(Path(os.environ['CLAUDE_CONFIG_DIR']) / 'private').touch()
''', '--profile', 'claude') as first:
        sandbox(other, '''
import os
storage = Path(os.environ['CLAUDE_SECURESTORAGE_CONFIG_DIR'])
assert (storage / '.oauth_refresh.lock').is_dir()
assert not (Path(os.environ['CLAUDE_CONFIG_DIR']) / 'private').exists()
temporary = storage / 'replacement'
temporary.write_text('{"token":"rotated"}')
temporary.replace(storage / '.credentials.json')
''', '--profile', 'claude')
        sandbox(repo, '''
import json
assert json.loads((Path.home() / '.claude/.credentials.json').read_text()) == {'token': 'rotated'}
''', '--profile', 'claude')
        first.communicate()
        assert first.returncode == 0
    if previous is None:
        login.unlink()
    else:
        login.write_bytes(previous)

    if Path('/persist/home/tester/.codex').exists():
        preserved = Path('/home/tester/Work/preserved-repo')
        repository(preserved)
        sandbox(preserved, "denied(lambda: Path('/persist/home/tester/Work/preserved-repo/.git/config').write_text('changed'))", '--rw', '/persist/home/tester/Work/preserved-repo/.git/config')

        with paused(preserved) as first, paused('/persist/home/tester/Work/preserved-repo') as second:
            for process in (first, second):
                process.communicate()
                assert process.returncode == 0
                assert not (preserved / '.lazygit.yml').exists()

    with paused(empty, """
root = Path.home() / '.codex'
(root / 'history.jsonl').write_text('previous prompt')
(root / 'session_index.jsonl').write_text('session name')
(root / 'thread-writer-locks/fixture').touch()
# Codex resolves the login path before the atomic replacement.
auth = (root / 'auth.json').resolve()
replacement = auth.with_suffix('.tmp')
replacement.write_text('{"token":"live"}')
replacement.replace(auth)
""", "--profile", "codex") as first:
        assert json.loads((Path.home() / '.codex/auth.json').read_text()) == {'token': 'live'}
        sandbox(empty, """
import json
root = Path.home() / '.codex'
assert (root / 'history.jsonl').read_text() == 'previous prompt'
assert (root / 'session_index.jsonl').read_text() == 'session name'
assert (root / 'thread-writer-locks/fixture').exists()
assert json.loads((root / 'auth.json').read_text()) == {'token': 'live'}
""", "--profile", "codex")
        sandbox(other, """
import json
root = Path.home() / '.codex'
assert not (root / 'history.jsonl').read_bytes()
assert not (root / 'session_index.jsonl').read_bytes()
assert not (root / 'thread-writer-locks/fixture').exists()
assert json.loads((root / 'auth.json').read_text()) == {'token': 'live'}
""", "--profile", "codex")
        first.communicate()
        assert first.returncode == 0
    sandbox(empty, "assert (Path.home() / '.codex/history.jsonl').read_text() == 'previous prompt'",
            "--profile", "codex")

    def stop_supervisor(signum):
        records = json.loads((registry / 'paths.json').read_text())
        record = next(entry for entry in records.values() if entry['path'] == str(empty / '.git'))
        owner, = record['owners']
        os.kill(int(owner.split(':')[0]), signum)

    # Keep a refresh if the last supervisor stops without cleanup.
    with paused(empty, """
auth = (Path.home() / '.codex/auth.json').resolve()
replacement = auth.with_suffix('.tmp')
replacement.write_text('{"token":"restart"}')
replacement.replace(auth)
""", "--profile", "codex") as first:
        sandbox(other, "pass", "--profile", "codex")
        stop_supervisor(signal.SIGKILL)
        first.communicate()
        assert first.returncode != 0
    login = Path.home() / ".codex/auth.json"
    assert json.loads(login.read_text()) == {"token": "restart"}
    sandbox(empty, """
import json
assert json.loads((Path.home() / '.codex/auth.json').read_text()) == {'token': 'restart'}
""", "--profile", "codex")

    def refreshing(token):
        return paused(empty, f"""
import json
(Path.home() / '.codex/sessions/memory').write_text('concurrent update')
replacement = Path.home() / '.codex/replacement'
replacement.write_text(json.dumps({{'token': {token!r}}}))
replacement.replace(Path.home() / '.codex/auth.json')
""", "--profile", "codex")

    with refreshing('late') as first:
        sandbox(empty, """
assert (Path.home() / '.codex/sessions/memory').read_text() == 'concurrent update'
""", "--profile", "codex")
        (empty / '.lazygit.yml').write_text('human edit')
        first.communicate()
        assert first.returncode == 0
        assert (empty / '.lazygit.yml').read_text() == 'human edit'
        assert json.loads(login.read_text()) == {"token": "late"}

    # Stop the supervisor after the client replaces the credential file.
    with refreshing('rotated') as first:
        stop_supervisor(signal.SIGTERM)
        first.communicate()
        assert first.returncode == 128 + signal.SIGTERM, first.returncode
    sandbox(empty, """
import json
token = Path.home() / '.codex/auth.json'
assert json.loads(token.read_text()) == {'token': 'rotated'}
token.unlink()
""", "--profile", "codex")
    sandbox(empty, "assert not (Path.home() / '.codex/auth.json').exists()", "--profile", "codex")
    # A host sign-in followed by a logout must not revive the old account.
    assert not login.exists()
    sandbox(empty, """
(Path.home() / '.codex/auth.json').resolve().write_text('{"token":"sandbox-only"}')
""", "--profile", "codex")
    with paused(empty, """
import json
assert json.loads((Path.home() / '.codex/auth.json').read_text())['token'] == 'sandbox-only'
""", "--profile", "codex") as first:
        login.write_text('{"token":"host-account"}')
        sandbox(other, """
import json
assert json.loads((Path.home() / '.codex/auth.json').read_text())['token'] == 'host-account'
""", "--profile", "codex")
        login.unlink()
        sandbox(other, "assert not (Path.home() / '.codex/auth.json').exists()", "--profile", "codex")
        first.communicate()
        assert first.returncode == 0
    sandbox(empty, "assert not (Path.home() / '.codex/auth.json').exists()", "--profile", "codex")
    print('passed: private settings, workspace history and concurrency', flush=True)
