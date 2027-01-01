"""Run module-generated yolo launchers on a disposable, offline host.

The wrappers mode substitutes a recording client to check launch semantics.
The cli mode drives the flake-pinned clients over a PTY, including Ctrl-G.
The lifecycle mode runs overlapping sessions with the flake launchers.
All modes use a disposable home and a private network namespace.
"""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from common import BIN, FLAGS, HOME, WORK, executable
from cli import cli
from lifecycle import lifecycle
from wrappers import wrappers


def main():
    manifest, mode, *inside = sys.argv[1:]
    config = json.loads(Path(manifest).read_text())
    if inside:
        {'cli': cli, 'lifecycle': lifecycle, 'wrappers': wrappers}[mode](config, inside[0])
        return

    # Each group needs its own home, sockets and recording files.
    groups = list(config['flakeLaunchers'] if mode == 'lifecycle' else FLAGS)
    if mode == 'cli':
        groups.append('agy')
    if mode == 'wrappers':
        groups.extend(['refresh', 'pi'])
    with ThreadPoolExecutor(max_workers=len(groups)) as pool:
        list(pool.map(lambda group: run_fixture(config, manifest, mode, group), groups))


def run_fixture(config, manifest, mode, group):
    with tempfile.TemporaryDirectory(prefix='agent-yolo-e2e-') as directory:
        fixture = Path(directory)
        home = fixture / 'home'
        for name in ('Work', BIN.relative_to(HOME), '.claude', '.codex', '.config/agents'):
            (home / name).mkdir(parents=True, exist_ok=True)
        (home / '.config/agents/AGENTS.md').write_text('shared instructions')
        for name in ('.codex/AGENTS.md', '.claude/CLAUDE.md'):
            (home / name).symlink_to('../.config/agents/AGENTS.md')
        for name in ('Reference notes', 'Extra reference', 'Shared code', 'Extra output', 'Other workspace/.git'):
            (home / name).mkdir(parents=True, exist_ok=True)
            (home / name / 'marker').write_text('fixture')
        (home / 'host-only').write_text('synthetic private host file')
        managed = Path(config['managed']['codex']) / '.codex/config.toml'
        (home / '.codex/config.toml').write_text(
            'model = "gpt-5"\ncheck_for_update_on_startup = false\n' + managed.read_text())
        (home / '.codex/auth.json').write_text('{"OPENAI_API_KEY":"sk-fixture-no-network"}')
        (home / '.claude/settings.json').write_text(json.dumps({
            'theme': 'dark', 'skipDangerousModePermissionPrompt': True,
            'env': {'ANTHROPIC_API_KEY': 'sk-ant-fixture-no-network'},
        }))
        (home / '.claude.json').write_text(json.dumps({
            'hasCompletedOnboarding': True, 'theme': 'dark',
            'customApiKeyResponses': {'approved': ['sk-ant-fixture-no-network'], 'rejected': []},
        }))
        passwd = fixture / 'passwd'
        passwd.write_text(f'tester:x:{os.getuid()}:{os.getgid()}::/home/tester:{config["bash"]}\n')
        runtime = f'/run/user/{os.getuid()}'
        # Use /dev/null for the devices and its device number for sysfs.
        command = [config['bwrap'], '--unshare-pid', '--unshare-net', '--die-with-parent',
                   '--tmpfs', '/', '--ro-bind', '/nix/store', '/nix/store',
                   '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp',
                   '--dev-bind', '/dev/null', '/dev/kvm',
                   '--dev-bind', '/dev/null', '/dev/vhost-vsock',
                   '--dev-bind', '/dev/null', '/dev/dri/renderD128',
                   '--dir', '/sys/dev/char/1:3/device',
                   '--dir', '/run/opengl-driver/share/vulkan/icd.d',
                   '--bind', str(home), str(HOME), '--ro-bind', str(passwd), '/etc/passwd',
                   '--bind', str(home / '.claude.json'), str(HOME / '.claude.json'),
                   '--ro-bind', config['certificates'], '/etc/static/ssl/certs',
                   '--symlink', '/etc/static/ssl/certs/ca-bundle.crt', '/etc/ssl/certs/ca-certificates.crt',
                   '--symlink', config['bash'], '/bin/bash', '--symlink', config['bash'], '/bin/sh',
                   '--dir', runtime, '--chdir', str(WORK), '--clearenv',
                   '--setenv', 'HOME', str(HOME), '--setenv', 'USER', 'tester',
                   '--setenv', 'XDG_RUNTIME_DIR', runtime, '--setenv', 'TERM', 'xterm-256color',
                   '--setenv', 'PATH', f'{BIN}:{config["path"]}',
                   '--setenv', 'LANG', 'C.UTF-8',
                   '--', config['python'], '-I', str(Path(__file__).parent), manifest, mode, group]
        if mode == "wrappers":
            nix = fixture / "nix"
            executable(nix, f"""import os, sys
from pathlib import Path
assert Path.cwd() == Path.home()
assert sys.argv[1] == "build"
link = Path(sys.argv[sys.argv.index("--out-link") + 1])
package = Path({config["updates"]!r}[link.name])
assert sys.argv[-2] == "--file" and sys.argv[-1].endswith("-update-" + link.name + ".nix")
if os.getenv("FAIL_BUILD"):
    sys.exit(42)
link.symlink_to(package)
""", config["python"])
            index = command.index("--")
            command[index:index] = ["--ro-bind", str(nix), str(Path(config["nix"]).resolve())]
        if mode == 'wrappers' and group != 'pi':
            probe = home / 'Work/probe'
            probe.touch()
            kind = 'claude' if group == 'refresh' else group
            index = command.index('--')
            command[index:index] = ['--ro-bind', str(probe), config['native'][kind]]
        if mode in ('cli', 'lifecycle'):
            # Substitute offline API settings in the disposable Nix generation.
            index = command.index('--')
            for kind, path in [('codex', '.codex/config.toml'), ('claude', '.claude/settings.json')]:
                source = home / path
                if mode == 'lifecycle':
                    # Native clients can replace their settings with an atomic rename.
                    source = fixture / kind
                    source.write_bytes((home / path).read_bytes())
                command[index:index] = ['--ro-bind', str(source), str(Path(config['managed'][kind]) / path)]
        timeout = 600 if mode == 'wrappers' else 240
        subprocess.run(command, check=True, timeout=timeout)


if __name__ == '__main__':
    main()
