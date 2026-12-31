from contextlib import closing
import json
import os
from pathlib import Path
import signal
import subprocess
import termios
import time
import tomllib

from common import HOME, Terminal, WORK, run, wait_ready


def check_codex_commands(native, command):
    for query in ('help login', 'completion fish', 'features list', 'plugin list',
                  '--no-daemon login status', '--yolo login status',
                  '--add-dir . login status', '--local-provider ollama login status'):
        args = query.split()
        expected = run([native, *args], timeout=30)
        actual = run([*command, '--', *args], timeout=30)
        assert actual.stdout == expected.stdout, query
        assert actual.stderr == expected.stderr, query
    # Doctor can report failed checks in the offline test environment.
    result = subprocess.run([*command, '--', 'doctor', '--json'], capture_output=True, timeout=30)
    assert result.stdout and 'schemaVersion' in json.loads(result.stdout), result.stderr
    result = run([*command, '--', '--no-daemon', 'app-server', '--print-startup-config'], timeout=30)
    assert json.loads(result.stdout)
    # Only a trusted workspace loads the project model setting.
    project = WORK / 'custom "project".v1'
    (project / '.codex').mkdir(parents=True)
    (project / '.codex/config.toml').write_text('model="gpt-5.3-codex"\n')
    profile = HOME / '.codex/custom.config.toml'
    profile.write_text('model_reasoning_effort="high"\n')
    config = profile.parent / 'config.toml'
    args = [command[0], '--no-sandbox', '--', '--no-daemon', '-C', str(project)]
    for selection in ([], ['-p', 'custom']):
        with closing(Terminal([*args, *selection], os.environ)) as terminal:
            terminal.until(lambda: 'gpt-5.3-codex' in terminal.text(), 'Codex ignored project settings')
            assert set(profile.parent.glob('*.config.toml')) == {profile}
            terminal.send(b'\x04')
            terminal.until(lambda: terminal.proc.poll() is not None, 'Codex did not exit')
            assert terminal.proc.returncode == 0, terminal.text()
        assert 'trust_level' not in config.read_text() + profile.read_text()
        assert tomllib.loads(profile.read_text())['model_reasoning_effort'] == 'high'
    for client in ([native], args):
        result = subprocess.run([*client, '-p', 'custom', '-p', 'custom', 'exec'], capture_output=True)
        assert result.returncode and b'cannot be used multiple times' in result.stderr, result
    (project / '.codex/config.toml').write_text('model = [')
    run([*args, 'features', 'list'], timeout=30)
    print('passed: Codex uses native profiles without saving workspace trust', flush=True)

    # A host MCP change must not alter the managed sandbox settings.
    run([native, 'mcp', 'add', 'host-only', '--', 'echo', '--profile', 'child'], timeout=30)
    assert 'host-only' in run([native, 'mcp', 'list'], timeout=30).stdout
    assert 'host-only' not in run([*command, '--', 'mcp', 'list'], timeout=30).stdout


def lifecycle(config, kind):
    # The outer network namespace has only loopback.
    command = [config['flakeLaunchers'][kind], '--network', 'host']
    state = HOME / ('.pi/agent' if kind == 'pi' else f'.{kind}')
    if kind == 'codex':
        check_codex_commands(config['native'][kind], command)
    if kind == 'pi':
        state.mkdir(parents=True)
        (state / 'auth.json').write_text('{"anthropic":{"type":"api_key","key":"fixture"}}')
        result = run([*command, '--', 'mcp', 'list'], timeout=60)
        assert 'playwright-lazy: connected' in result.stdout, result
        assert not (WORK / '.pi-browser').exists()
        output = HOME / 'Other workspace/.pi-browser'
        output.mkdir(mode=0o555)
        result = run([*command, '--workspace', str(output.parent), '--', 'mcp', 'list'], timeout=60)
        assert 'playwright-lazy: connected' in result.stdout, result
        output.rmdir()
        command = [*command, '--auth-provider', 'claude']
    registry = Path(f'/tmp/agent-sandbox-reservations-{os.getuid()}')
    slow_exits = set()

    def quit_client(terminal, key):
        if key != 'Ctrl-D':
            terminal.send(key.encode())
            terminal.until(lambda: key in terminal.text(), f'{kind} did not accept {key}')
        start = time.monotonic()
        terminal.send(b'\x04' if key == 'Ctrl-D' else b'\r')
        if kind == 'claude' and key == 'Ctrl-D':
            terminal.until(lambda: 'ctrl+d again' in terminal.text().lower(), 'Claude did not ask for confirmation')
            terminal.send(b'\x04')
        terminal.until(lambda: terminal.proc.poll() is not None, f'{kind} did not exit on {key}')
        assert terminal.proc.returncode == 0, (kind, key, terminal.text())
        assert termios.tcgetattr(terminal.slave) == terminal.saved, (kind, key, 'terminal settings changed')
        elapsed = time.monotonic() - start
        print(f'{kind} exited with {key} in {elapsed:.2f}s', flush=True)
        # Allow one scheduling delay on a busy runner. Check both exit orders.
        if elapsed >= 3:
            assert key not in slow_exits, f'{kind} took at least three seconds on both {key} exits'
            slow_exits.add(key)

    def cleaned_up():
        return (not any(registry.glob('scratch-*'))
                and not any(Path('/tmp').glob('*-dbus-proxy.*'))
                and json.loads((registry / 'paths.json').read_text()) == {})

    def shell(terminal, marker, suffix=''):
        terminal.send(b'!')
        time.sleep(0.25)
        terminal.send(f'echo ready > {marker}{suffix}'.encode())
        terminal.until(lambda: marker in terminal.text(), f'{kind} did not accept the shell command')
        # Codex treats Enter during a paste as a newline.
        time.sleep(0.5)
        terminal.send(b'\r')
        terminal.until(lambda: (WORK / marker).exists(), f'{kind} did not run the shell command')

    def wait_cleanup(stop):
        # The supervisor can outlive the wrapper.
        deadline = time.monotonic() + 5
        while not cleaned_up() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert cleaned_up(), (kind, stop.name, 'incomplete cleanup')

    # Start both clients before either reaches the prompt.
    with closing(Terminal(command, os.environ)) as first, closing(Terminal(command, os.environ)) as peer:
        wait_ready(first, kind)
        wait_ready(peer, kind)
        shell(first, 'started', '; sleep 60')
        first.proc.kill()
        first.proc.wait(timeout=10)
        shell(peer, 'survived')
        quit_client(peer, '/quit' if kind == 'pi' else '/exit')
    wait_cleanup(signal.SIGKILL)

    for stop in (signal.SIGHUP, signal.SIGTERM):
        restart = command
        if kind == 'codex':
            action = 'resume' if stop == signal.SIGHUP else 'fork'
            restart = [*command, action, '--last']
        with closing(Terminal(restart, os.environ)) as terminal:
            wait_ready(terminal, kind)
            if stop == signal.SIGHUP:
                terminal.hangup()
            else:
                terminal.proc.terminate()
                terminal.proc.wait(timeout=10)
        wait_cleanup(stop)

    for older_first in (True, False):
        with closing(Terminal(command, os.environ)) as first:
            wait_ready(first, kind)
            other = [*command, '--workspace', str(HOME / 'Other workspace')]
            with closing(Terminal(other, os.environ)) as second:
                wait_ready(second, kind)
                leaving, survivor = (first, second) if older_first else (second, first)
                quit_client(leaving, 'Ctrl-D')
                survivor.send(b'still-running')
                survivor.until(lambda: 'still-running' in survivor.text(), f'{kind} lost the other session')
                survivor.send(b'\x15')
                survivor.until(lambda: 'still-running' not in survivor.text(), f'{kind} did not clear the draft')
                quit_client(survivor, '/quit' if kind == 'pi' else '/exit')
        assert cleaned_up(), kind
    print(f'passed: {kind} overlapping sessions, restart and cleanup', flush=True)
