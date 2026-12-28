"""Run module-generated yolo launchers on a disposable, offline host.

The wrappers mode substitutes a recording client to check launch semantics.
The cli mode drives the flake-pinned clients over a PTY, including Ctrl-G.
The lifecycle mode runs overlapping sessions with the flake launchers.
All modes use a disposable home and a private network namespace.
"""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import errno
import fcntl
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import pty
import pyte
import re
import select
import signal
from socketserver import UnixStreamServer
import struct
import subprocess
import sys
import tempfile
import termios
from threading import Event, Thread
import time
import tomllib


HOME = Path('/home/tester')
WORK = HOME / 'Work'
BIN = HOME / '.local/bin'
FLAGS = {'codex': '--dangerously-bypass-approvals-and-sandbox',
         'claude': '--dangerously-skip-permissions'}


def executable(path, body, python):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f'#!{python}\n' + body)
    path.chmod(0o755)


def link(path, target):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.unlink(missing_ok=True)
    path.symlink_to(target)


def run(command, **kwargs):
    result = subprocess.run(command, capture_output=True, text=True, **kwargs)
    assert result.returncode == 0, (command, result.returncode, result.stdout, result.stderr)
    return result


def check_update(config, kind):
    launcher = config['cases']['all']['launchers'][kind]
    state = HOME / '.local/state/nix/agent-clients'
    link_path = state / kind
    rejected = subprocess.run([launcher, 'update', '--impure'], capture_output=True)
    assert rejected.returncode and not link_path.exists(), rejected
    run([launcher, 'update'])
    assert link_path.readlink() == Path(config['updates'][kind])
    failed = subprocess.run([launcher, 'update'], env=dict(os.environ, FAIL_BUILD='1'))
    assert failed.returncode == 42, failed
    result = run([launcher, '--version'])
    assert result.stdout.strip() == f'updated-{kind}', result
    denied = subprocess.run([launcher, '--rw', str(state), '--version'], capture_output=True)
    assert denied.returncode and b'agent state' in denied.stderr, denied
    link_path.unlink()
    link(WORK / 'bin' / kind, Path(config['updates'][kind]) / 'bin' / kind)
    link_path.symlink_to(WORK)
    assert 'updated-' not in run([launcher, '--version']).stdout
    link_path.unlink()


def check_browser(sandbox, kind):
    # Discovery alone does not start Chromium. Run a tool in the real profile.
    run([*sandbox, '--profile', kind, '--', sys.executable, '-c', """
import json, subprocess, sys
from pathlib import Path

state, config = (('.pi/agent', 'mcp.json') if sys.argv[1] == 'pi' else ('.claude', '.claude.json'))
root = Path.home() / state
assert not Path('.mcp.json').exists()
assert next((root / 'browser').glob('*/browser')).is_dir()
server = json.loads((root / config).read_text())['mcpServers']['playwright-lazy']
with subprocess.Popen([server['command'], *server.get('args', [])],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
    def rpc(number, method, **params):
        request = dict(jsonrpc='2.0', method=method, params=params)
        if number:
            request['id'] = number
        print(json.dumps(request), file=process.stdin, flush=True)
        if number:
            reply = next(r for r in map(json.loads, process.stdout) if r.get('id') == number)
            return reply['result']

    rpc(1, 'initialize', protocolVersion='2025-03-26', capabilities={}, clientInfo=dict(name='test', version='1'))
    rpc(None, 'notifications/initialized')
    page = rpc(2, 'tools/call', name='browser_navigate', arguments=dict(url='about:blank'))
    assert 'Page URL: about:blank' in page['content'][0]['text'], page
    image = rpc(3, 'tools/call', name='browser_take_screenshot', arguments=dict(type='png'))
    assert any(item['type'] == 'image' for item in image['content']), image['content'][0]['text']
    process.stdin.close()
    assert process.wait(timeout=10) == 0
""", kind], timeout=60)


def check_pi(config):
    sandbox = [config['sandbox'], '--network', 'host']
    state = HOME / '.pi/agent'
    state.mkdir(parents=True)
    (state / 'AGENTS.md').symlink_to(HOME / '.config/agents/AGENTS.md')
    (state / 'auth.json').write_text('{"token":"initial"}')
    (state / 'extensions').mkdir()
    (state / 'extensions/local.ts').touch()
    (state / '.git').mkdir()
    (state / 'sessions').mkdir()
    (state / 'sessions/example').write_text('session')
    env = dict(os.environ, PI_OPENAI_API_KEY='fixture', LLAMA_BASE_URL='http://localhost:8080')
    run([*sandbox, '--profile', 'pi', '--vsock', '--gpu', '--', sys.executable, '-c', """
import os
from pathlib import Path
state = Path.home() / '.pi/agent'
assert (state / 'AGENTS.md').read_text() != 'shared instructions'
assert (state / 'skills/writing-well/SKILL.md').is_file()
assert not (state / 'extensions/local.ts').exists()
for name in ['settings.json', 'keybindings.json', 'mcp.json', 'skills']:
    assert os.statvfs(state / name).f_flag & os.ST_RDONLY, name
assert (state / 'auth.json').read_text() == '{"token":"initial"}'
assert (state / 'auth.json').samefile(os.environ['PI_SANDBOX_AUTH_FILE'])
(state / 'auth.json').write_text('{"token":"next"}')
assert os.statvfs(state / 'AGENTS.md').f_flag & os.ST_RDONLY
assert os.statvfs(state / '.git').f_flag & os.ST_RDONLY
assert not (state / 'sessions/example').exists()
(state / 'sessions/example').write_text('resumed')
assert os.environ['PI_OPENAI_API_KEY'] == 'fixture'
assert os.environ['LLAMA_BASE_URL'] == 'http://localhost:8080'
assert not (Path.home() / '.codex').exists()
assert not (Path.home() / '.claude').exists()
assert not (Path.home() / 'host-only').exists()
"""], env=env)
    assert (state / 'sessions/example').read_text() == 'session'
    assert json.loads((state / 'auth.json').read_text()) == {'token': 'initial'}
    run([*sandbox, '--profile', 'pi', '--', sys.executable, '-c', """
import json
from pathlib import Path
assert (Path.home() / '.pi/agent/sessions/example').read_text() == 'resumed'
assert json.loads((Path.home() / '.pi/agent/auth.json').read_text()) == {'token': 'next'}
"""])
    # Pi must write through the shared path even with Syd enabled.
    (state / 'auth.json').write_text('{"fixture":{"type":"api_key","key":"test"}}')
    run([config['cases']['all']['launchers']['pi'], 'auth', 'logout', 'fixture'])
    run([*sandbox, '--profile', 'pi', '--', sys.executable, '-c', """
import json
from pathlib import Path
assert json.loads((Path.home() / '.pi/agent/auth.json').read_text()) == {}
"""])
    assert 'fixture' in json.loads((state / 'auth.json').read_text())
    custom = HOME / 'custom state'
    for value, expected in [(str(custom), custom),
                          ('relative', WORK / 'relative'), ('~/custom', HOME / 'custom')]:
        run([*sandbox, '--profile', 'pi', '--workspace', str(HOME / 'Other workspace'),
             '--', sys.executable, '-c', """
import os, sys
from pathlib import Path
assert not (Path.home() / '.pi/agent').exists()
assert os.environ['PI_CODING_AGENT_DIR'] == sys.argv[1]
(Path(sys.argv[1]) / 'marker').touch()
""", str(expected)], env=dict(env, PI_CODING_AGENT_DIR=value))
        assert not (expected / 'marker').exists()
    run([*sandbox, '--profile', 'pi', '--', 'true'], env=dict(env, PI_CODING_AGENT_DIR='relative'))
    assert not (WORK / '~').exists()
    alias = HOME / 'pi-alias'
    alias.symlink_to(state)
    for args in (['--rw', str(state)], ['--workspace', str(state / 'sessions')],
                 ['--rw', str(state.parent)], ['--rw', str(alias)],
                 ['--profile', 'codex', '--rw', str(custom)],
                 ['--profile', 'pi', '--rw', str(state)]):
        result = subprocess.run([*sandbox, *args, '--', 'true'],
                                env=dict(env, PI_CODING_AGENT_DIR=str(custom)),
                                capture_output=True, text=True)
        assert result.returncode and 'agent state must use --profile' in result.stderr, result
    other = subprocess.run([*sandbox, '--profile', 'pi', '--', 'true'],
                           env=dict(env, PI_CODING_AGENT_DIR='~/.codex'),
                           capture_output=True, text=True)
    assert other.returncode and 'agent state must use --profile' in other.stderr, other
    broad = subprocess.run([*sandbox, '--profile', 'pi', '--', 'true'],
                           env=dict(env, PI_CODING_AGENT_DIR=str(HOME)),
                           capture_output=True, text=True)
    assert broad.returncode and 'refusing broad filesystem grant' in broad.stderr, broad
    for profile in ('default', 'codex', 'claude'):
        run([*sandbox, '--profile', profile, '--', sys.executable, '-c', """
import os
from pathlib import Path
assert 'PI_OPENAI_API_KEY' not in os.environ
assert not (Path.home() / '.pi/agent').exists()
"""], env=env)
    disabled = subprocess.run([config['withoutPi'], '--profile', 'pi', '--', 'true'],
                              capture_output=True, text=True)
    assert disabled.returncode and 'unknown sandbox profile: pi' in disabled.stderr, disabled
    run([config['cases']['all']['launchers']['pi'], '--vsock', '--gpu', '--', '--version'])
    result = run([config["cases"]["all"]["launchers"]["pi"], "--", "mcp", "list"])
    assert "playwright-lazy: connected" in result.stdout, result
    for kind in ('pi', 'claude'):
        check_browser(sandbox, kind)
    check_update(config, "pi")
    state.rename(state.with_name('original'))
    state.symlink_to('/tmp')
    result = subprocess.run([*sandbox, '--profile', 'pi', '--', 'true'],
                            capture_output=True, text=True)
    assert result.returncode and 'refusing broad filesystem grant' in result.stderr, result
    print('passed: shared Pi profile, sessions, instructions and environment isolation', flush=True)


def combined_cases(config):
    return (case for case in config['cases'].values() if FLAGS.keys() <= case['launchers'].keys())


def wrappers(config, group):
    if group == 'pi':
        check_pi(config)
        return
    if group in FLAGS:
        run([config['sandbox'], '--network', 'host', '--profile', group,
             '--', sys.executable, '-c', """
import json, os, sys
from pathlib import Path
profile = Path(sys.argv[1])
skills = '.agents/skills' if sys.argv[2] == 'codex' else '.claude/skills'
assert (profile / skills / 'writing-well/SKILL.md').is_file()
for source in profile.rglob('*'):
    path = Path.home() / source.relative_to(profile)
    if source.is_file():
        if path.name == '.claude.json':
            path = Path(os.environ['CLAUDE_CONFIG_DIR']) / path.name
            assert json.loads(path.read_text()) == json.loads(source.read_text()), path
        else:
            assert os.statvfs(path).f_flag & os.ST_RDONLY, path
            assert path.read_bytes() == source.read_bytes(), path
assert os.statvfs(Path.home() / skills).f_flag & os.ST_RDONLY
""", config['managed'][group], group])
    journal_marker = Path('/var/log/journal/marker')
    journal_marker.parent.mkdir(parents=True)
    journal_marker.write_text('journal fixture')

    class DockerHandler(BaseHTTPRequestHandler):
        def do_GET(self):
            assert self.path == '/info'
            body = b'{"SecurityOptions":["name=rootless"]}'
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    socket_path = Path(os.environ['XDG_RUNTIME_DIR']) / 'docker.sock'
    with UnixStreamServer(str(socket_path), DockerHandler) as docker:
        Thread(target=docker.serve_forever, daemon=True).start()
        try:
            check_wrappers(config, group)
        finally:
            docker.shutdown()


def check_wrappers(config, group):
    probe = WORK / 'probe'
    executable(probe, '''import json, os, socket, sys, tomllib
from pathlib import Path
profile_config = None
profile_name = None
if sys.argv[1:2] == ['--profile']:
    profile_name = sys.argv[2]
    profile_config = tomllib.loads((Path.home() / '.codex' / (profile_name + '.config.toml')).read_text())
    del sys.argv[1:3]
if sys.argv[1:] == ['--version']:
    print('fixture-1')
    raise SystemExit(0)
if sys.argv[1:] == ['--help']:
    print('fixture client' if Path('/home/tester/Work/legacy-client').exists() else '--no-daemon')
    raise SystemExit(0)
record = {'argv': sys.argv[1:], 'env': dict(os.environ), 'cwd': os.getcwd(),
          'profile_config': profile_config, 'profile_name': profile_name,
          'host_visible': Path.home().joinpath('host-only').exists(),
          'kvm_visible': Path('/dev/kvm').is_char_device(),
          'tun_visible': Path('/dev/net/tun').is_char_device(),
          'docker_visible': Path(os.environ['XDG_RUNTIME_DIR']).joinpath('docker.sock').is_socket(),
          'journal_visible': Path('/var/log/journal/marker').exists(),
          'codex_state': Path.home().joinpath('.codex/auth.json').exists()}
state = Path(os.environ.get('CLAUDE_CONFIG_DIR', Path.home())) / '.claude.json'
if Path(sys.argv[0]).name == 'claude' and state.exists():
    record['trusted'] = json.loads(state.read_text()).get('projects', {}).get(os.getcwd(), {}).get('hasTrustDialogAccepted')
instructions = Path.home() / ('.codex/AGENTS.md' if Path(sys.argv[0]).name == 'codex' else '.claude/CLAUDE.md')
record['instructions'] = instructions.read_text() if instructions.exists() else None
try:
    with instructions.open('r+'):
        pass
    record['instructions_writable'] = True
except OSError:
    record['instructions_writable'] = False
if 'check-login' in sys.argv:
    login = state.parent / '.credentials.json'
    assert json.loads(login.read_text())['claudeAiOauth']['accessToken'] == 'next'
if 'review' in sys.argv:
    import subprocess
    assert record['codex_state'] and not record['host_visible']
    assert json.loads((state.parent / '.credentials.json').read_text()) == {'token': 'claude'}
    assert not (Path.home() / '.pi/agent').exists()
    expected = b'updated-claude' if 'updated' in sys.argv else b'fixture-1'
    assert subprocess.check_output(['claude', '--version']).strip() == expected
if 'probe-devices' in sys.argv:
    for device in ('/dev/kvm', '/dev/vhost-vsock', '/dev/dri/renderD128'):
        fd = os.open(device, os.O_RDWR)
        os.write(fd, b'fixture')
        os.close(fd)
if 'probe-tun' in sys.argv:
    fd = os.open('/dev/net/tun', os.O_RDWR)
    os.write(fd, b'fixture')
    os.close(fd)
if 'probe-docker' in sys.argv:
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(3)
        client.connect(os.environ['DOCKER_HOST'].removeprefix('unix://'))
if 'probe-grants' in sys.argv:
    record['grants'] = {}
    for name in ('Reference notes', 'Extra reference', 'Shared code', 'Extra output', 'Other workspace/.git'):
        marker = Path.home() / name / 'marker'
        readable = marker.read_text().startswith('fixture')
        try:
            with marker.open('a') as stream:
                stream.write('written')
            writable = True
        except OSError:
            writable = False
        record['grants'][name] = [readable, writable]
with Path('/home/tester/Work/calls.jsonl').open('a') as stream:
    stream.write(json.dumps(record) + '\\n')
if '-p' in sys.argv:
    login = Path(os.environ.get('CLAUDE_SECURESTORAGE_CONFIG_DIR', state.parent)) / '.credentials.json'
    if login.is_file() and 'claudeAiOauth' in json.loads(login.read_text()):
        import time
        time.sleep(0.5)
        replacement = login.with_suffix('.tmp')
        replacement.write_text(json.dumps({'claudeAiOauth': {'accessToken': 'next', 'refreshToken': 'rotated',
                                                             'expiresAt': int(time.time() + 3600) * 1000}}))
        replacement.replace(login)
    if Path('fail-refresh').exists():
        raise SystemExit(1)
    state.write_text(json.dumps({**json.loads(state.read_text()), 'modelCache': 'fresh'}))
    raise SystemExit(0)
if 'check-refresh' in sys.argv:
    assert json.loads(state.read_text()).get('modelCache') == 'fresh', 'missing model cache'
print(json.dumps(record))
raise SystemExit(23 if 'exit-23' in sys.argv else 0)
''', config['python'])
    for kind in FLAGS:
        link(BIN / kind, probe)
    env = dict(os.environ, EDITOR='fixture-editor --wait', VISUAL='fixture-visual -f',
               HOST_SECRET='synthetic-host-secret', EXTRA_ENV='extra-fixture')
    payload = ['resume', 'two words', '', 'line one\nline two', '$(literal)', '--no-sandbox', '--kvm', '--docker', '--journal', '--help']
    calls = WORK / 'calls.jsonl'
    stamp = HOME / '.claude/yolo-refresh'

    def invoke(launcher, args, environ=env, code=0):
        calls.unlink(missing_ok=True)
        result = subprocess.run([launcher, *args], env=environ, capture_output=True,
                                text=True)
        assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        records = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        return result, records

    if group == 'refresh':
        check_refresh(config, invoke, env, stamp)
        login = HOME / '.claude/.credentials.json'
        login.write_text('{"claudeAiOauth":{"refreshToken":"fixture","expiresAt":1}}')
        launcher = config['cases']['all']['launchers']['claude']
        calls.unlink(missing_ok=True)
        with closing(Terminal([launcher, 'check-login'], env)) as terminal:
            terminal.until(lambda: calls.exists() and '-p' in calls.read_text(),
                           'Claude did not start the refresh')
            terminal.hangup()
        saved = login.parent / '.agent-sandbox-auth.json'
        assert json.loads(saved.read_text())['auth']['claudeAiOauth']['refreshToken'] == 'rotated'
        run([launcher, 'check-login'])
        assert sum('-p' in json.loads(line)['argv'] for line in calls.read_text().splitlines()) == 1
        print('passed: Claude saves the refresh on terminal hangup', flush=True)

        login.write_text('{"claudeAiOauth":{"refreshToken":"second","expiresAt":1}}')
        calls.unlink()
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(lambda _: run([launcher, 'check-login']), range(2)))
        run([launcher, 'check-login'])
        records = [json.loads(line) for line in calls.read_text().splitlines()]
        assert sum('-p' in record['argv'] for record in records) == 1
        assert 'second' in login.read_text()
        print('passed: Claude shares one startup refresh', flush=True)
        return
    check_update(config, group)

    for case in config['cases'].values():
        for kind, launcher in case['launchers'].items():
            if kind != group:
                continue
            stamp.write_text(f'fixture-1 {int(time.time())}\n')
            for bypass in (False, True):
                result, records = invoke(launcher, (['--no-sandbox'] if bypass else []) + payload)
                assert len(records) == 1, records
                record = records[0]
                sandboxed = case['sandbox'] and not bypass
                prefix = [FLAGS[kind]] + (['--no-daemon'] if kind == 'codex' and sandboxed else [])
                assert record['argv'] == [*prefix, *payload], record
                assert record['cwd'] == str(WORK), record
                assert record['host_visible'] == (not sandboxed), record
                expected = Path(config['instructions']).read_text() if sandboxed else 'shared instructions'
                assert record['instructions'] == expected, record
                assert record['instructions_writable'] == (not sandboxed), record
                assert record['kvm_visible'] == (not sandboxed), record
                assert record['docker_visible'] == (not sandboxed or case['docker']), record
                assert record['journal_visible'] == (not sandboxed or case['journal']), record
                actual = record['env']
                if sandboxed:
                    assert ('DOCKER_HOST' in actual) == case['docker'], record
                for name in ('EDITOR', 'VISUAL'):
                    assert actual.get(name) == env[name], (name, record)
                assert ('HOST_SECRET' in actual) == (not sandboxed), record
                if kind == 'claude':
                    assert actual.get('IS_SANDBOX') == '1', record
                    assert actual.get('CLAUBBIT') == '1', record
                    assert actual.get('CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC') == '1', record
                    assert (actual.get('CLAUDE_CODE_DISABLE_AUTO_MEMORY') == '1') == sandboxed, record
                    assert (actual.get('CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS') == '1') == sandboxed, record
                    assert record['trusted'] is True, record
                assert ('outside the sandbox' in result.stderr) == (bypass and case['sandbox']), result.stderr
            print(f'passed: {kind}-yolo sandbox={case["sandbox"]}, docker={case["docker"]}, journal={case["journal"]}', flush=True)
            # Check shared parsing once per agent and sandbox mode.
            if not FLAGS.keys() <= case['launchers'].keys() or case['docker'] or case['journal']:
                continue
            if case['sandbox']:
                failed, records = invoke(launcher, ["update", "--fixture"], code=1)
                assert "usage:" in failed.stderr and not records
            else:
                _, records = invoke(launcher, ['update', '--fixture'], environ=dict(
                    env, DISABLE_AUTOUPDATER='1', CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC='1'))
                assert len(records) == 1 and records[0]['argv'] == ['update', '--fixture'], records
                assert records[0]['host_visible'] and records[0]['cwd'] == str(HOME), records
                if kind == 'claude':
                    assert 'DISABLE_AUTOUPDATER' not in records[0]['env'], records
                    assert 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' not in records[0]['env'], records
            prefix = [FLAGS[kind]] + (['--no-daemon'] if kind == 'codex' and case['sandbox'] else [])
            _, records = invoke(launcher, ['--', '--help'])
            assert records[-1]['argv'] == [*prefix, '--help'], records
            help_args = ['help', 'login', '--', '--no-daemon', '--yolo']
            _, records = invoke(launcher, ['--', *help_args])
            assert records[-1]['argv'] == [*prefix, *help_args], records
            result, records = invoke(launcher, ['--help'])
            assert not records, records
            for flag in ('--kvm', '--tun', '--vsock', '--gpu', '--docker', '--journal'):
                assert flag in result.stdout + result.stderr, result
                _, records = invoke(launcher, ['--', flag])
                assert records[-1]['argv'] == [*prefix, flag], records
                failed, records = invoke(launcher, [flag, '--no-sandbox'], code=1)
                assert 'sandbox options require' in failed.stderr and not records, failed
            for mode in ('private', 'internet', 'host'):
                option = '--network'
                assert option in result.stdout + result.stderr, result
                _, records = invoke(launcher, ['--', option, mode])
                assert records[-1]['argv'] == [*prefix, option, mode], records
                failed, records = invoke(launcher, [option, mode, '--no-sandbox'], code=1)
                assert 'sandbox options require' in failed.stderr and not records, failed
            for option in ('--workspace', '--ro', '--rw', '--env', '--hide', '--profile', '--network', '--allow-host'):
                result, records = invoke(launcher, [option], code=1)
                assert 'requires a value' in result.stderr and not records, result
            _, records = invoke(launcher, ['--', '--ro', 'agent argument'])
            assert records[-1]['argv'] == [*prefix, '--ro', 'agent argument'], records
            result, records = invoke(launcher, ['--ro', str(HOME / 'Reference notes'), '--no-sandbox'], code=1)
            assert 'sandbox options require' in result.stderr and not records, result
            grant_args = ['--workspace', str(HOME / 'Other workspace'),
                          '--rw', str(WORK),
                          '--ro', str(HOME / 'Reference notes'), '--ro=' + str(HOME / 'Extra reference'),
                          '--rw', str(HOME / 'Shared code'), '--rw=' + str(HOME / 'Extra output'),
                          '--env', 'HOST_SECRET', '--env=EXTRA_ENV', '--profile=' + kind]
            if case['sandbox']:
                _, records = invoke(launcher, ['--journal', 'resume'])
                assert records[-1]['argv'] == [*prefix, 'resume'], records
                assert records[-1]['journal_visible'] and not records[-1]['host_visible'], records
                _, records = invoke(launcher, ['--network', 'host', 'resume'])
                assert records[-1]['argv'] == [*prefix, 'resume'], records
                failed, records = invoke(launcher, ['--network', 'private', '--ro', 'missing-input'], code=1)
                assert 'path does not exist:' in failed.stderr and 'missing-input' in failed.stderr and not records, failed
                failed, records = invoke(launcher, ['--network', 'private', '--allow-host', 'bad/name'], code=1)
                assert 'invalid --allow-host' in failed.stderr and not records, failed
                failed, records = invoke(launcher, ['--network', 'private', '--allow-host=peer.test', 'resume'], code=1)
                assert '/dev/net/tun' in failed.stderr and not records, failed
                _, records = invoke(launcher, ['--docker', 'probe-docker'])
                assert records[-1]['argv'] == [*prefix, 'probe-docker'], records
                assert records[-1]['docker_visible'] and not records[-1]['host_visible'], records
                _, records = invoke(launcher, ['--kvm', '--vsock', '--gpu', 'probe-devices'])
                assert records[-1]['argv'] == [*prefix, 'probe-devices'], records
                assert records[-1]['kvm_visible'] and not records[-1]['host_visible'], records
                tun = Path('/dev/net/tun')
                tun.parent.mkdir(exist_ok=True)
                tun.symlink_to('/dev/null')
                try:
                    _, records = invoke(launcher, ['--tun', 'probe-tun'])
                    assert records[-1]['argv'] == [*prefix, 'probe-tun'], records
                    assert records[-1]['tun_visible'] and not records[-1]['host_visible'], records
                finally:
                    tun.unlink()
                for git_write in (False, True):
                    workspace_args = (['--workspace=~/Other workspace'] if git_write else
                                      ['--workspace', '../Other workspace'])
                    _, records = invoke(launcher, workspace_args + grant_args[2:] + (['--no-syd', '--git-write'] if git_write else []) + ['--', 'probe-grants'])
                    record = records[-1]
                    assert record['argv'] == [*prefix, 'probe-grants'], record
                    assert record['cwd'] == str(HOME / 'Other workspace'), record
                    assert record['env']['HOST_SECRET'] == env['HOST_SECRET'], record
                    assert record['env']['EXTRA_ENV'] == env['EXTRA_ENV'], record
                    if kind == 'codex':
                        trust = record['profile_config']
                        assert trust['projects'][str(HOME / 'Other workspace')]['trust_level'] == 'trusted', trust
                    assert record['grants'] == {
                        'Reference notes': [True, False], 'Extra reference': [True, False],
                        'Shared code': [True, True], 'Extra output': [True, True],
                        'Other workspace/.git': [True, git_write]}, record
                    if kind == 'claude':
                        assert record['trusted'] is True, record
                        assert str(HOME / 'Other workspace') not in json.loads((HOME / '.claude.json').read_text()).get('projects', {})
                _, records = invoke(launcher, ['--network', 'host', '--profile', 'default', 'resume'])
                assert not records[-1]['codex_state'], records
            else:
                result, records = invoke(launcher, ['--journal'], code=1)
                assert 'sandbox options require' in result.stderr and not records, result
                result, records = invoke(launcher, ['--docker'], code=1)
                assert 'sandbox options require' in result.stderr and not records, result
                result, records = invoke(launcher, ['--kvm'], code=1)
                assert 'sandbox options require' in result.stderr and not records, result
                result, records = invoke(launcher, grant_args, code=1)
                assert 'sandbox options require' in result.stderr and not records, result
            invoke(launcher, ['exit-23'], code=23)
            print(f'passed: {kind}-yolo arguments, environment, exit status, sandbox={case["sandbox"]}', flush=True)

    if group != 'codex':
        return

    launcher = config['cases']['all']['launchers']['codex']
    # Count client invocations instead of timing a shared CI runner.
    import base64
    from datetime import UTC, datetime, timedelta
    login = HOME / '.codex/auth.json'
    previous = login.read_bytes()
    try:
        for expiry, days_old, expected in ((3600, 0, 0), (60, 0, 2), (3600, 2, 2), (None, 0, 2)):
            refreshed = datetime.now(UTC) - timedelta(days=days_old)
            token = 'opaque'
            if expiry:
                payload = json.dumps({'exp': int(time.time()) + expiry}).encode()
                token = 'e30.' + base64.urlsafe_b64encode(payload).decode().rstrip('=') + '.eA'
            login.write_text(json.dumps({'last_refresh': refreshed.isoformat(),
                                         'tokens': {'access_token': token}}))
            calls.unlink(missing_ok=True)
            with closing(Terminal([launcher, 'resume'], env)) as terminal:
                terminal.until(lambda: terminal.proc.poll() is not None, 'Codex startup stalled')
                assert terminal.proc.returncode == 0, terminal.text()
            records = [json.loads(line)['argv'] for line in calls.read_text().splitlines()]
            assert sum('--print-startup-config' in args for args in records) == expected, records
            assert records[-1][-1] == 'resume', records
    finally:
        login.write_bytes(previous)
    (HOME / '.claude/.credentials.json').write_text('{"token":"claude"}')
    _, records = invoke(launcher, ['--profile', 'codex', '--profile=claude', 'review'])
    assert records[-1]['argv'][-1] == 'review', records
    run([config['cases']['all']['launchers']['claude'], 'update'])
    _, records = invoke(launcher, ['--profile=claude', '--profile', 'codex', 'review', 'updated'])
    assert records[-1]['argv'][-2:] == ['review', 'updated'], records
    (HOME / '.local/state/nix/agent-clients/claude').unlink()
    failed, records = invoke(launcher, ['--profile', 'codex', '--profile', 'codex'], code=1)
    assert 'duplicate agent profile' in failed.stderr and not records, failed
    cache = HOME / '.codex/models_cache.json'
    cache.write_text('host')
    check = """
import json
from pathlib import Path
home = Path.home()
assert (home / '.codex/models_cache.json').read_text() == 'workspace'
for kind in ['codex', 'claude']:
    root = home / ('.' + kind)
    assert (root / 'sessions/review').read_text() == kind
    assert not (root / 'temp').exists()
    assert not (root / '.agent-sandbox-auth.json').exists()
    assert json.loads((root / ('auth.json' if kind == 'codex' else '.credentials.json')).read_text()) == {'token': kind}
"""
    run([config['sandbox'], '--profile', 'claude', '--profile', 'codex', '--', sys.executable, '-c', """
from pathlib import Path
import json
cache = Path.home() / '.codex/models_cache.json'
assert cache.read_bytes() == b''
cache.write_text('workspace')
for kind in ['codex', 'claude']:
    root = Path.home() / ('.' + kind)
    (root / 'sessions/review').write_text(kind)
    (root / 'temp').touch()
    (root / ('auth.json' if kind == 'codex' else '.credentials.json')).resolve().write_text(json.dumps({'token': kind}))
"""])
    run([config['sandbox'], '--profile', 'codex', '--profile', 'claude', '--', sys.executable, '-c', check])
    run([config['sandbox'], '--profile', 'codex', '--', sys.executable, '-c',
         "from pathlib import Path; assert not (Path.home() / '.claude').exists()"])
    run([config['sandbox'], '--profile', 'codex', '--workspace', str(HOME / 'Other workspace'),
         '--', sys.executable, '-c', "from pathlib import Path; assert not (Path.home() / '.codex/models_cache.json').read_bytes()"])
    assert cache.read_text() == 'host'
    print('passed: shared profiles isolate state and retain independent credentials and sessions', flush=True)
    _, records = invoke(launcher, ['remote-control'])
    [remote] = records
    assert remote['argv'] == ['remote-control', '--no-daemon'], remote
    assert remote['profile_name'] is None, remote
    assert remote['codex_state'] and not remote['host_visible'], remote
    _, records = invoke(launcher, ['remote-control', '--no-daemon'])
    assert records[-1]['argv'] == remote['argv'], records
    for case in config['cases'].values():
        if 'codex' in case['launchers']:
            flags = ['--no-sandbox'] if case['sandbox'] else []
            result, records = invoke(case['launchers']['codex'], [*flags, 'remote-control'], code=1)
            assert 'remote-control requires the agent sandbox' in result.stderr and not records, result

    legacy = WORK / 'legacy-client'
    for older_client in (False, True):
        if older_client:
            legacy.touch()
        for args in ([], ['resume', '--last'], ['fork', '--last']):
            _, records = invoke(launcher, args)
            expected = [FLAGS['codex']] + ([] if older_client else ['--no-daemon']) + args
            assert records[-1]['argv'] == expected, records
    legacy.unlink()
    print('passed: sandboxed Codex disables daemon for new, resume and fork; older clients remain compatible', flush=True)

    # Supply trust only in the launch profile, preserving shared user settings.
    target = WORK / 'quoted "workspace"'
    target.mkdir()
    config_path = HOME / '.codex/config.toml'
    original = '# keep this comment\nmodel = "gpt-5"\n'
    config_path.write_text(original)
    inode = config_path.stat().st_ino
    profile_names = set()
    for args in (['-C', target.name], ['--cd=' + str(target)], ['resume', '--cd', str(target)]):
        _, records = invoke(launcher, args)
        trust = records[-1]['profile_config']
        assert trust == {'projects': {str(target): {'trust_level': 'trusted'}}}, trust
        profile_names.add(records[-1]['profile_name'])
        assert config_path.read_text() == original
        assert config_path.stat().st_ino == inode
    assert len(profile_names) == 1, profile_names
    generated = HOME / '.codex' / (next(iter(profile_names)) + '.config.toml')
    assert not generated.exists()
    custom = HOME / '.codex/custom.config.toml'
    custom.write_text('model_reasoning_effort = "high"\n')
    for args in (['-p', 'custom'], ['--profile=custom'], ['-pcustom']):
        result, records = invoke(launcher, ['--', *args, '-C', str(target)], code=1)
        assert not records and 'custom.config.toml' in result.stderr, result
    assert config_path.read_text() == original
    assert custom.read_text() == 'model_reasoning_effort = "high"\n'
    print('passed: Codex trust profiles follow -C/--cd, reject undeclared profiles and leave user config untouched', flush=True)

    # App-server accepts config overrides, but rejects the CLI's --profile.
    # Exercise both sandboxed and unsandboxed launchers, with globals before
    # the subcommand and a quoted workspace path.
    profiles = set((HOME / '.codex').glob('*.config.toml'))
    for case in combined_cases(config):
        for globals_ in ([], ['-m', 'gpt-5'], ['-c', 'model="app-server"', '--enable', 'fixture']):
            args = [*globals_, '-C', str(target), 'app-server', '--listen', 'stdio://']
            _, records = invoke(case['launchers']['codex'], ['--', *args])
            record = records[-1]
            assert record['profile_name'] is None, record
            assert record['argv'][0] == '--config', record
            assert tomllib.loads(record['argv'][1]) == {
                'projects': {str(target): {'trust_level': 'trusted'}}}, record
            prefix = [FLAGS['codex']] + (['--no-daemon'] if case['sandbox'] else [])
            assert record['argv'][2:] == [*prefix, *args], record
    assert set((HOME / '.codex').glob('*.config.toml')) == profiles
    assert config_path.read_text() == original
    assert config_path.stat().st_ino == inode
    print('passed: Codex app-server uses a trust override without profiles or shared config writes', flush=True)

    # Model another client atomically updating shared settings during launches.
    stopped = Event()
    def update_settings():
        count = 0
        while not stopped.is_set():
            temporary = config_path.with_suffix('.next')
            temporary.write_text(f'# concurrent update {count}\nmodel = "gpt-5"\n')
            temporary.replace(config_path)
            count += 1
            stopped.wait(0.01)
    writer = Thread(target=update_settings)
    writer.start()
    processes = []
    try:
        for _ in range(4):
            processes.append(subprocess.Popen([launcher, '-C', str(target), 'concurrent'],
                                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
        for proc in processes:
            stdout, stderr = proc.communicate()
            assert proc.returncode == 0, stderr
            record = json.loads(stdout)
            assert record['profile_name'] in profile_names, record
            assert record['profile_config']['projects'][str(target)]['trust_level'] == 'trusted', record
    finally:
        stopped.set()
        writer.join()
        for proc in processes:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    assert config_path.read_text().startswith('# concurrent update ')
    assert '[projects' not in config_path.read_text()
    # A readable but non-writable main config must also work.
    original = config_path.read_bytes()
    config_path.chmod(0o400)
    try:
        invoke(launcher, ['-C', str(target)])
        assert config_path.read_bytes() == original
    finally:
        config_path.chmod(0o600)
    print('passed: concurrent Codex launches preserve external config updates and accept a read-only user config', flush=True)

    # Neither a local PATH entry nor a standalone install can select the client.
    link(BIN / 'codex', '/bin/false')
    for relative in ('bin/codex', 'codex'):
        standalone = HOME / '.codex/packages/standalone/current' / relative
        link(standalone, '/bin/false')
        _, records = invoke(config['cases']['all']['launchers']['codex'], ['standalone'])
        assert records[-1]['argv'] == [FLAGS['codex'], '--no-daemon', 'standalone'], records
        standalone.unlink()
    print('passed: pinned Codex takes precedence over local binaries', flush=True)


def check_refresh(config, invoke, env, stamp):
    stamp.write_text(f'fixture-1 {int(time.time())}\n')
    launcher = config['cases']['all']['launchers']['claude']
    _, records = invoke(launcher, ['--online', 'resume'],
                        environ=dict(env, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC='1'))
    assert len(records) == 1 and 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' not in records[0]['env'], records
    assert records[0]['argv'] == [FLAGS['claude'], 'resume'], records
    original = (HOME / '.claude.json').read_bytes()
    stamp.unlink()
    _, records = invoke(launcher, ['--refresh', 'resume', 'check-refresh'])
    assert not stamp.exists() and (HOME / '.claude.json').read_bytes() == original
    assert len(records) == 2, records
    assert records[0]['argv'] == ['-p', '/model', '--strict-mcp-config', '--settings', '{"disableAllHooks":true}'], records
    assert records[0]['env'].get('DISABLE_AUTOUPDATER') == '1', records
    assert 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' not in records[0]['env'], records
    assert records[1]['argv'] == [FLAGS['claude'], 'resume', 'check-refresh'], records
    _, records = invoke(launcher, ['resume'])
    assert len(records) == 1 and not stamp.exists()
    host = config['cases']['unsandboxed']['launchers']['claude']
    for stale in ('old-version 0\n', 'fixture-1 0\n'):
        stamp.write_text(stale)
        _, records = invoke(host, ['resume'])
        assert len(records) == 2 and stamp.read_text().startswith('fixture-1 '), records
    for timestamp in ('', 'not-a-number', '1+2', '+1', '-1', '0x10', '1 2',
                      '9' * 100, '0000000000', '0000000008', '9999999999',
                      str(int(time.time()) + 86400),
                      str(int(time.time()) - 7 * 24 * 3600)):
        stamp.write_text(f'fixture-1 {timestamp}\n')
        started = int(time.time())
        result, records = invoke(host, ['resume'])
        assert len(records) == 2, (timestamp, result.stderr, records)
        assert records[0]['argv'][0:2] == ['-p', '/model'], records
        assert records[1]['argv'] == [FLAGS['claude'], 'resume'], records
        version, refreshed = stamp.read_text().split()
        assert version == 'fixture-1' and started <= int(refreshed) <= int(time.time()), timestamp
    for age in (0, 7 * 24 * 3600 - 60):
        stamp.write_text(f'fixture-1 {int(time.time()) - age}\n')
        previous_stamp = stamp.read_text()
        _, records = invoke(host, ['resume'])
        assert len(records) == 1 and stamp.read_text() == previous_stamp, records
    print('passed: Claude rejects malformed, oversized and future timestamps on the host', flush=True)
    previous_stamp = stamp.read_text()
    (WORK / 'fail-refresh').touch()
    result, records = invoke(launcher, ['--refresh', 'resume'])
    assert len(records) == 2 and 'refresh failed' in result.stderr, (result.stderr, records)
    assert not stamp.with_name('yolo-refresh.next').exists()
    assert stamp.read_text() == previous_stamp, 'failed refresh replaced the cache stamp'
    print('passed: Claude online mode, model refresh, cached startup and failed-refresh fallback', flush=True)


class Terminal:
    """Bounded PTY driver; interpret incremental redraws and retain failure output."""

    def __init__(self, command, env):
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 140, 0, 0))
        self.saved = termios.tcgetattr(slave)
        self.slave = slave
        def controlling_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        self.proc = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave,
                                     env=env, preexec_fn=controlling_terminal)
        self.screen = pyte.Screen(140, 40)
        self.stream = pyte.ByteStream(self.screen)
        self.output = b''
        self.scan = b''

    def send(self, data):
        os.write(self.master, data)

    def pump(self):
        if not select.select([self.master], [], [], 0.1)[0]:
            return
        try:
            chunk = os.read(self.master, 65536)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            return
        self.output = (self.output + chunk)[-16000:]
        self.stream.feed(chunk)
        self.scan += chunk
        # Crossterm queries cursor position; terminal feature/color probes
        # must be answered just as a real terminal would answer them.
        for query, reply in ((b'\x1b[6n', b'\x1b[1;1R'),
                             (b'\x1b[c', b'\x1b[?1;2c'),
                             (b'\x1b]10;?\x1b\\', b'\x1b]10;rgb:ffff/ffff/ffff\x1b\\'),
                             (b'\x1b]11;?\x1b\\', b'\x1b]11;rgb:0000/0000/0000\x1b\\')):
            while query in self.scan:
                self.send(reply)
                self.scan = self.scan.replace(query, b'', 1)
        self.scan = self.scan[-64:]

    def text(self):
        return '\n'.join(self.screen.display)

    def until(self, condition, description, *, timeout=15):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.pump()
            if condition():
                return
            if self.proc.poll() is not None:
                break
        raise AssertionError(f'{description}\nexit={self.proc.poll()}\n{self.text()[-16000:]}\nraw={self.output[-500:]!r}')

    def hangup(self):
        os.close(self.master)
        self.master = None
        self.proc.wait(timeout=10)

    def close(self):
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGTERM)
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(self.proc.pid, signal.SIGKILL)
                self.proc.wait(timeout=3)
        if self.master is not None:
            os.close(self.master)
        os.close(self.slave)


def wait_ready(terminal, kind):
    def screen():
        return re.sub(r'\s+', '', terminal.text()).lower()

    def ready():
        if kind == 'codex':
            return 'gpt-5' in screen() and '›' in terminal.text()
        if kind == 'pi':
            return 'tester/' in screen() and '|' in terminal.text()
        return 'bypasspermissions' in screen()

    terminal.until(lambda: ready() or (kind == 'claude' and 'doyouwanttousethisapikey?' in screen()),
                   f'{kind} composer did not become ready', timeout=60 if kind == 'pi' else 15)
    if kind == 'pi':
        assert 'mcpserversneedattention' not in screen(), terminal.text()
    if not ready():
        # Approve only the synthetic API key in the disposable home.
        terminal.send(b'\x1b[A\r')
        terminal.until(ready, f'{kind} did not become ready after fixture-key approval')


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
        return (not any((state / '.sandbox-logins').iterdir())
                and not any(registry.glob('scratch-*'))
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
        with closing(Terminal(command, os.environ)) as terminal:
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


def codex_refresh(launcher, interrupt, *args):
    import base64
    from http.server import ThreadingHTTPServer

    def tokens(expiry, refresh):
        account = dict(chatgpt_account_id='fixture', chatgpt_user_id='test', chatgpt_plan_type='plus')
        claims = {'exp': expiry, 'email': 'fixture@example.invalid', 'https://api.openai.com/auth': account}
        payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip('=')
        token = f'e30.{payload}.eA'
        return dict(id_token=token, access_token=token, refresh_token=refresh)

    requests = []
    started = Event()
    stalled = interrupt == 'stall'
    release = Event()

    class Refresh(BaseHTTPRequestHandler):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            requests.append(request['refresh_token'])
            if interrupt == 'retry' and len(requests) == 1:
                self.send_error(503)
                return
            started.set()
            if stalled and not release.is_set():
                release.wait(timeout=45)
                return
            # Keep the first request open while the second launcher starts.
            time.sleep(0.5)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(tokens(int(time.time()) + 3600, 'next')).encode())

    auth = HOME / '.codex/auth.json'
    previous = auth.read_bytes()
    auth.write_text(json.dumps(dict(auth_mode='chatgpt', last_refresh='2020-01-01T00:00:00Z',
                                    tokens=dict(tokens(1, interrupt), account_id='fixture'))))
    try:
        with ThreadingHTTPServer(('127.0.0.1', 0), Refresh) as server:
            Thread(target=server.serve_forever, daemon=True).start()
            try:
                env = dict(os.environ, CODEX_REFRESH_TOKEN_URL_OVERRIDE=f'http://127.0.0.1:{server.server_port}/refresh')
                prefix = [launcher, '--env', 'CODEX_REFRESH_TOKEN_URL_OVERRIDE', '--']
                command = [*prefix, 'app-server', '--print-startup-config']
                if interrupt == 'Ctrl-C':
                    for query in (['resume', '--help'], ['-C', str(WORK), 'login', 'status'],
                                  ['--add-dir', '.', 'login', 'status']):
                        probe = Terminal([*prefix, *query], env)
                        try:
                            probe.until(lambda: probe.proc.poll() is not None, 'Codex query did not exit')
                            assert probe.proc.returncode == 0 and not requests, (probe.text(), requests)
                        finally:
                            probe.close()
                terminal = Terminal([*prefix, *args], env)
                try:
                    terminal.until(started.is_set, 'Codex did not refresh on startup')
                    if interrupt in ('hangup', 'retry'):
                        terminal.hangup()
                    elif stalled:
                        terminal.send(b'\x03')
                        assert terminal.proc.wait(timeout=38) == 0
                        release.set()
                        requests.clear()
                    elif interrupt == 'shell':
                        os.killpg(terminal.proc.pid, signal.SIGHUP)
                        run(command, env=env, timeout=30)
                        assert terminal.proc.wait(timeout=10) == 129
                    else:
                        terminal.send(b'\x03')
                        run(command, env=env, timeout=30)
                        terminal.until(lambda: terminal.proc.poll() is not None, 'Codex ignored Ctrl-C')
                        assert terminal.proc.returncode == 0, terminal.text()
                        assert termios.tcgetattr(terminal.slave) == terminal.saved
                finally:
                    terminal.close()
                run(command, env=env, timeout=30)
                expected = 2 if interrupt == 'retry' else 1
                assert requests == [interrupt] * expected, requests
                saved = json.loads((auth.parent / '.agent-sandbox-auth.json').read_text())
                assert saved['auth']['tokens']['refresh_token'] == 'next'
            finally:
                server.shutdown()
    finally:
        auth.write_bytes(previous)
    print(f'passed: Codex login survives {interrupt}', flush=True)


def cli(config, group):
    editor = BIN / 'fixture-editor'
    executable(editor, '''import json, os, sys
from pathlib import Path
prompt = Path(sys.argv[-1])
record = {'argv': sys.argv[1:], 'before': prompt.read_text(),
          'tty': [os.isatty(fd) for fd in (0, 1, 2)], 'cwd': os.getcwd()}
prompt.write_text('edited-in-external-editor')
result = Path('editor-result.json')
result.with_suffix('.tmp').write_text(json.dumps(record))
result.with_suffix('.tmp').replace(result)
''', config['python'])
    launchers = config['cases']['all']['launchers']
    if group == 'claude':
        version = run([config['native']['claude'], '--version']).stdout.split()[0]
        (HOME / '.claude/yolo-refresh').write_text(f'{version} {int(time.time())}\n')
    for kind, launcher in launchers.items():
        if kind != group:
            continue
        version = run([launcher, '--version']).stdout.strip()
        print(f'testing real {kind}-yolo: {version}', flush=True)
        if kind == 'codex':
            codex_refresh(launcher, 'Ctrl-C')
            codex_refresh(launcher, 'stall')
            codex_refresh(launcher, 'hangup', 'features', 'list')
            codex_refresh(launcher, 'retry')
            codex_refresh(launcher, 'hangup', '-C', str(WORK), '-m', 'gpt-5')
            codex_refresh(launcher, 'shell', 'fixture prompt')
            sandbox = [config['sandbox'], '--network', 'host', '--profile', 'codex', '--']
            # Start without a host login so it cannot hide a lost sandbox login.
            (HOME / '.codex/auth.json').unlink()
            run([launcher, 'login', '--with-api-key'], input='sk-fixture-first')
            run([launcher, 'login', 'status'])
            older = Terminal([launcher, '--no-alt-screen'], os.environ)
            try:
                older.until(lambda: '›' in older.text(), 'Codex did not open before logout')
                run([launcher, 'logout'])
                status = subprocess.run([launcher, 'login', 'status'], capture_output=True, text=True)
                assert status.returncode == 1 and 'Not logged in' in status.stderr, status
                run([launcher, 'login', '--with-api-key'], input='sk-fixture-no-network')
                run([launcher, 'login', 'status'])
                older.hangup()
            finally:
                older.close()
            run([launcher, 'login', 'status'])
            saved = json.loads((HOME / '.codex/.agent-sandbox-auth.json').read_text())
            assert saved['auth']['OPENAI_API_KEY'] == 'sk-fixture-no-network'
            print('passed: Codex login, logout and sign-in with an older session open', flush=True)
            run([*sandbox, sys.executable, '-c', """
from pathlib import Path
import json, time
entry = dict(session_id='12345678-1234-1234-1234-123456789012', ts=int(time.time()), text='previous-fixture-prompt')
(Path.home() / '.codex/history.jsonl').write_text(json.dumps(entry) + chr(10))
"""])
        previous_index = None
        for variable in ('EDITOR', 'VISUAL'):
            result = WORK / 'editor-result.json'
            result.unlink(missing_ok=True)
            env = dict(os.environ)
            env.pop('VISUAL', None)
            env['EDITOR'] = f'{editor} --editor'
            if variable == 'VISUAL':
                env['VISUAL'] = f'{editor} --visual'
            args = ['--no-alt-screen'] if kind == 'codex' else []
            terminal = Terminal([launcher, *args], env)
            try:
                wait_ready(terminal, kind)
                if kind == 'codex' and variable == 'EDITOR':
                    # The composer can appear before Codex loads the prompt history.
                    time.sleep(0.75)
                    terminal.send(b'\x10')
                    terminal.until(lambda: 'previous-fixture-prompt' in terminal.text(),
                                   'Ctrl-P did not recall the previous prompt')
                    terminal.send(b'\x15')
                    terminal.until(lambda: 'previous-fixture-prompt' not in terminal.text(),
                                   'Ctrl-U did not clear the previous prompt')
                terminal.send(b'original-editor-draft')
                terminal.until(lambda: 'original-editor-draft' in terminal.text(), f'{kind} did not accept input')
                terminal.send(b'\x07')
                terminal.until(result.exists, f'{kind} {variable}: Ctrl-G did not launch editor')
                record = json.loads(result.read_text())
                assert 'original-editor-draft' in record['before'], record
                assert record['argv'][0] == f'--{variable.lower()}', record
                assert all(record['tty']), record
                assert record['cwd'] == str(WORK), record
                terminal.until(lambda: 'edited-in-external-editor' in terminal.text(), f'{kind} did not restore edited draft')
                terminal.send(b'\x15')
                # Send distinct key events: TUIs can treat a combined control
                # sequence and text write as pasted input.
                terminal.until(lambda: 'edited-in-external-editor' not in terminal.text(),
                               f'{kind} did not clear the edited draft')
                terminal.send(b'/exit')
                terminal.until(lambda: '/exit' in terminal.text(), f'{kind} did not accept the exit command')
                terminal.send(b'\r')
                terminal.until(lambda: terminal.proc.poll() is not None, f'{kind} did not exit')
                assert terminal.proc.returncode == 0, terminal.text()
                assert termios.tcgetattr(terminal.slave) == terminal.saved, f'{kind} left terminal settings changed'
                if kind == 'codex':
                    assert 'trust_level' not in (HOME / '.codex/config.toml').read_text()
                    [index] = (HOME / '.codex/sessions').glob('*/.sqlite/state_*.sqlite')
                    assert not list(index.parent.glob('logs_*.sqlite'))
                    if previous_index is not None:
                        assert index.stat().st_ino == previous_index
                    previous_index = index.stat().st_ino
                print(f'passed: real {kind}-yolo {variable} editor round trip and terminal cleanup', flush=True)
            finally:
                terminal.close()

        if kind == 'claude':
            # Remove the offline API key before checking the OAuth login.
            (HOME / '.claude/settings.json').write_text('{"theme":"dark"}')
            login = HOME / '.claude/.credentials.json'
            oauth = dict(accessToken='fixture', refreshToken='fixture', expiresAt=int(time.time()+7200)*1000,
                         scopes=['user:inference', 'user:profile'])
            login.write_text(json.dumps({'claudeAiOauth': oauth}))
            assert json.loads(run([launcher, 'auth', 'status']).stdout)['loggedIn']
            run([launcher, 'auth', 'logout'])
            status = subprocess.run([launcher, 'auth', 'status'], capture_output=True, text=True)
            assert not json.loads(status.stdout)['loggedIn'], status
            assert json.loads(login.read_text()) == {'claudeAiOauth': oauth}
            print('passed: Claude logout preserves the host login', flush=True)


def main():
    manifest, mode, *inside = sys.argv[1:]
    config = json.loads(Path(manifest).read_text())
    if inside:
        {'cli': cli, 'lifecycle': lifecycle, 'wrappers': wrappers}[mode](config, inside[0])
        return

    # Each group needs its own home, sockets and recording files.
    groups = list(config['flakeLaunchers'] if mode == 'lifecycle' else FLAGS)
    if mode == 'wrappers':
        groups.extend(['refresh', 'pi'])
    with ThreadPoolExecutor(max_workers=len(groups)) as pool:
        list(pool.map(lambda group: run_fixture(config, manifest, mode, group), groups))


def run_fixture(config, manifest, mode, group):
    with tempfile.TemporaryDirectory(prefix='agent-yolo-e2e-') as directory:
        fixture = Path(directory)
        home = fixture / 'home'
        for name in ('Work', '.local/bin', '.claude', '.codex', '.config/agents'):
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
                   '--ro-bind', str(Path(__file__).resolve()), '/test.py',
                   '--dir', runtime, '--chdir', str(WORK), '--clearenv',
                   '--setenv', 'HOME', str(HOME), '--setenv', 'USER', 'tester',
                   '--setenv', 'XDG_RUNTIME_DIR', runtime, '--setenv', 'TERM', 'xterm-256color',
                   '--setenv', 'PATH', f'{BIN}:{config["path"]}',
                   '--setenv', 'LANG', 'C.UTF-8',
                   '--', config['dbus'], f'--config-file={config["dbusConfig"]}', '--',
                   config['python'], '/test.py', manifest, mode, group]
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
