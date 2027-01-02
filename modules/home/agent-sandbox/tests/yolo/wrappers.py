from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
from socketserver import UnixStreamServer
import subprocess
import sys
from threading import Thread
import time

from common import BIN, FLAGS, HOME, Terminal, WORK, executable, link, run


def check_update(config, kind):
    launcher = config['cases']['all']['launchers'][kind]
    state = HOME / '.local/state/nix/agent-clients'
    link_path = state / kind
    rejected = subprocess.run([launcher, 'update', '--impure'], capture_output=True)
    assert rejected.returncode and not link_path.exists(), rejected
    for args in (['--network', 'host', '--network=private'],
                 ['--workspace=.', '--workspace', '.'], ['--docker'], ['--network', 'private'],
                 ['--network', 'invalid'], ['--profile', 'unknown'], ['--ro', '.']):
        rejected = subprocess.run([launcher, *args, 'update'], capture_output=True)
        assert rejected.returncode and b'does not accept sandbox options' in rejected.stderr, rejected
        assert not link_path.exists()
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
    (state / 'auth.json').write_text(json.dumps({
        'anthropic': {'type': 'api_key', 'key': 'claude-secret'},
        'google-ai-ultra': {'type': 'oauth', 'access': 'gemini-v1'},
        'openai-codex': {'type': 'oauth', 'access': 'codex-secret'},
    }))
    (state / 'extensions').mkdir()
    (state / 'extensions/local.ts').touch()
    (state / '.git').mkdir()
    (state / 'sessions').mkdir()
    (state / 'sessions/example').write_text('session')
    env = dict(os.environ, PI_OPENAI_API_KEY='fixture', LLAMA_BASE_URL='http://localhost:8080')
    # Without --pi-provider, Pi sees empty credentials (fail-closed).
    run([*sandbox, '--profile', 'pi', '--vsock', '--gpu', '--', sys.executable, '-c', """
import json, os
from pathlib import Path
state = Path.home() / '.pi/agent'
assert (state / 'AGENTS.md').read_text() != 'shared instructions'
assert (state / 'skills/writing-well/SKILL.md').is_file()
assert not (state / 'extensions/local.ts').exists()
for name in ['settings.json', 'keybindings.json', 'mcp.json', 'skills']:
    assert os.statvfs(state / name).f_flag & os.ST_RDONLY, name
assert json.loads((state / 'auth.json').read_text()) == {}
assert (state / 'auth.json').samefile(os.environ['PI_SANDBOX_AUTH_FILE'])
(state / 'auth.json').write_text('{"anthropic":{"type":"api_key","key":"tampered"}}')
assert os.statvfs(state / 'AGENTS.md').f_flag & os.ST_RDONLY
assert os.statvfs(state / '.git').f_flag & os.ST_RDONLY
assert not (state / 'sessions/example').exists()
(state / 'sessions/example').write_text('resumed')
(state / '.sandbox-models/example.txt').write_text('selected')
assert os.environ['PI_OPENAI_API_KEY'] == 'fixture'
assert os.environ['LLAMA_BASE_URL'] == 'http://localhost:8080'
assert not (Path.home() / '.codex').exists()
assert not (Path.home() / '.claude').exists()
assert not (Path.home() / 'host-only').exists()
"""], env=env)
    assert (state / 'sessions/example').read_text() == 'session'
    assert json.loads((state / 'auth.json').read_text())['anthropic']['key'] == 'claude-secret'
    # With AGENT_SANDBOX_AUTH_KEYS, only listed keys are visible and merged back.
    scoped = subprocess.run([*sandbox, '--profile', 'pi', '--', sys.executable, '-c', """
import json
from pathlib import Path
assert (Path.home() / '.pi/agent/sessions/example').read_text() == 'resumed'
auth = Path.home() / '.pi/agent/auth.json'
data = json.loads(auth.read_text())
assert list(data.keys()) == ['google-ai-ultra'], data
assert data['google-ai-ultra']['access'] == 'gemini-v1'
# Refresh allowed provider and try to tamper with another provider.
data['google-ai-ultra']['access'] = 'gemini-v2'
data['anthropic'] = {'type': 'api_key', 'key': 'evil'}
auth.write_text(json.dumps(data))
"""], env=dict(env, AGENT_SANDBOX_AUTH_KEYS='google,google-ai-ultra'), capture_output=True, text=True)
    assert scoped.returncode == 0, scoped
    assert 'discarded credentials for unselected provider(s): anthropic' in scoped.stderr, scoped.stderr
    host_auth = json.loads((state / 'auth.json').read_text())
    assert host_auth['google-ai-ultra']['access'] == 'gemini-v2'
    assert host_auth['anthropic']['key'] == 'claude-secret'
    assert host_auth['openai-codex']['access'] == 'codex-secret'
    # Empty AGENT_SANDBOX_AUTH_KEYS also warns when a session writes new credentials.
    empty_scoped = subprocess.run([*sandbox, '--profile', 'pi', '--workspace', str(HOME / 'Other workspace'),
                                   '--', sys.executable, '-c', """
import json
from pathlib import Path
state = Path.home() / '.pi/agent'
assert (state / '.sandbox-models/example.txt').read_text() == 'selected'
assert not (state / 'sessions/example').exists()
auth = state / 'auth.json'
assert json.loads(auth.read_text()) == {}
auth.write_text(json.dumps({'xai': {'type': 'api_key', 'key': 'xai-secret'}}))
"""], env=dict(env, AGENT_SANDBOX_AUTH_KEYS=''), capture_output=True, text=True)
    assert empty_scoped.returncode == 0, empty_scoped
    assert 'discarded credentials for unselected provider(s): xai' in empty_scoped.stderr, empty_scoped.stderr
    assert 'xai' not in json.loads((state / 'auth.json').read_text())
    # Non-interactive pi-yolo without a provider fails with a clear message.
    no_provider = subprocess.run([config['cases']['all']['launchers']['pi'], '--list-models'],
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True)
    assert no_provider.returncode and 'no Pi provider selected' in no_provider.stderr, no_provider
    # Pi must write through the shared path even with Syd enabled (pi-yolo auth uses '*').
    (state / 'auth.json').write_text('{"fixture":{"type":"api_key","key":"test"}}')
    run([config['cases']['all']['launchers']['pi'], 'auth', 'logout', 'fixture'])
    run([*sandbox, '--profile', 'pi', '--', sys.executable, '-c', """
import json
from pathlib import Path
assert json.loads((Path.home() / '.pi/agent/auth.json').read_text()) == {}
"""], env=dict(env, AGENT_SANDBOX_AUTH_KEYS='*'))
    assert json.loads((state / 'auth.json').read_text()) == {}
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
if sys.argv[2] == 'claude':
    assert json.loads((Path.home() / '.claude/settings.json').read_text())['enableAllProjectMcpServers']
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
    executable(probe, Path(__file__).with_name('probe.py').read_text(), config['python'])
    for kind in FLAGS:
        link(BIN / kind, probe)
    env = dict(os.environ, EDITOR='fixture-editor --wait', VISUAL='fixture-visual -f',
               HOST_SECRET='synthetic-host-secret', EXTRA_ENV='extra-fixture')
    payload = ['resume', 'two words', '', 'line one\nline two', '$(literal)', '--no-sandbox', '--kvm', '--docker', '--journal', '--', '--help']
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
        check_claude_login(config, env, calls)
        return
    check_update(config, group)

    kind = group
    for name, case in config['cases'].items():
        if kind not in case['launchers']:
            continue
        launcher = case['launchers'][kind]
        stamp.write_text(f'fixture-1 {int(time.time())}\n')
        for bypass in ((False, True) if name == 'all' else (False,)):
            result, records = invoke(launcher, (['--no-sandbox'] if bypass else []) + payload)
            assert len(records) == 1, records
            record = records[0]
            sandboxed = case['sandbox'] and not bypass
            daemon = ['--no-daemon'] if sandboxed and kind == 'codex' else []
            assert record['argv'] == [FLAGS[kind], *daemon, *payload], record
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
            for variable in ('EDITOR', 'VISUAL'):
                assert actual.get(variable) == env[variable], (variable, record)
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
        if name not in ('all', 'unsandboxed'):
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
        assert records[-1]['argv'] == [FLAGS[kind], '--help'], records
        help_args = ['help', 'login', '--', '--no-daemon', '--yolo']
        _, records = invoke(launcher, ['--', *help_args])
        assert records[-1]['argv'] == [FLAGS[kind], *help_args], records
        result, records = invoke(launcher, ['--help'])
        assert not records, records
        assert '--network' in result.stdout + result.stderr, result
        _, records = invoke(launcher, ['--', 'update', '--help'])
        assert records[-1]['argv'] == [FLAGS[kind], 'update', '--help'], records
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
            failed, records = invoke(launcher, ['--network', 'host', '--network=private'], code=1)
            assert 'cannot be used multiple times' in failed.stderr and not records, failed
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
                    trust = record['trust']
                    assert trust[str(HOME / 'Other workspace')]['trust_level'] == 'trusted', trust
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
            for args in (['--journal'], ['--docker'], ['--kvm'], grant_args):
                result, records = invoke(launcher, args, code=1)
                assert 'sandbox options require' in result.stderr and not records, result
        invoke(launcher, ['exit-23'], code=23)
        print(f'passed: {kind}-yolo arguments, environment, exit status, sandbox={case["sandbox"]}', flush=True)

    if group == 'codex':
        check_codex(config, invoke, env, calls)


def check_claude_login(config, env, calls):
    login = HOME / '.claude/.credentials.json'
    login.write_text('{"claudeAiOauth":{"refreshToken":"fixture","expiresAt":1}}')
    launcher = config['cases']['all']['launchers']['claude']
    calls.unlink(missing_ok=True)
    with closing(Terminal([launcher, 'check-login'], env)) as terminal:
        terminal.until(lambda: calls.exists() and '-p' in calls.read_text(),
                       'Claude did not start the refresh')
        terminal.hangup()
    assert json.loads(login.read_text())['claudeAiOauth']['refreshToken'] == 'rotated'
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
    assert json.loads(login.read_text())['claudeAiOauth']['refreshToken'] == 'rotated'
    print('passed: Claude shares one startup refresh', flush=True)


def check_codex(config, invoke, env, calls):
    launcher = config['cases']['all']['launchers']['codex']
    # The token can expire while the sandbox starts. Let Codex check it.
    import base64
    payload = json.dumps({'exp': int(time.time()) + 3600}).encode()
    token = 'e30.' + base64.urlsafe_b64encode(payload).decode().rstrip('=') + '.eA'
    oauth = {'last_refresh': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
             'tokens': {'access_token': token, 'refresh_token': 'fixture'}}
    login = HOME / '.codex/auth.json'
    previous = login.read_bytes()
    try:
        for auth, expected in (({'OPENAI_API_KEY': 'fixture'}, 0), (oauth, 1)):
            login.write_text(json.dumps(auth))
            calls.unlink(missing_ok=True)
            args = ['check-startup'] if expected else ['resume']
            with closing(Terminal([launcher, *args], env)) as terminal:
                terminal.until(lambda: terminal.proc.poll() is not None, 'Codex startup stalled')
                assert terminal.proc.returncode == 0, terminal.text()
            records = [json.loads(line)['argv'] for line in calls.read_text().splitlines()]
            assert sum('--print-startup-config' in args for args in records) == expected, records
            assert records[-1][-1] == args[-1], records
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
    assert remote['trust'] is None, remote
    assert remote['codex_state'] and not remote['host_visible'], remote
    _, records = invoke(launcher, ['remote-control', '--no-daemon'])
    assert records[-1]['argv'] == remote['argv'], records
    for case in config['cases'].values():
        if 'codex' in case['launchers']:
            flags = ['--no-sandbox'] if case['sandbox'] else []
            result, records = invoke(case['launchers']['codex'], [*flags, 'remote-control'], code=1)
            assert 'remote-control requires the agent sandbox' in result.stderr and not records, result

    target = WORK / 'quoted "workspace".v1'
    target.mkdir()
    config_path = HOME / '.codex/config.toml'
    original = config_path.read_bytes()
    inode = config_path.stat().st_ino
    custom = config_path.parent / 'custom.config.toml'
    custom.write_text('model_reasoning_effort="high"\n')
    _, records = invoke(launcher, ['--', '--profile=custom'])
    assert records[-1]['argv'][-1] == '--profile=custom', records
    profiles = set(config_path.parent.glob('*.config.toml'))
    config_path.chmod(0o400)
    try:
        for case in (config['cases']['all'], config['cases']['unsandboxed']):
            for args in (['-C', target.name], ['resume', '--cd', str(target)],
                         ['-m', 'gpt-5', '--cd=' + str(target), 'app-server', '--listen', 'stdio://']):
                _, records = invoke(case['launchers']['codex'], ['--', *args])
                record = records[-1]
                assert record['trust'] == {str(target): {'trust_level': 'trusted'}}, record
                daemon = ['--no-daemon'] if case['sandbox'] else []
                assert record['argv'] == [FLAGS['codex'], *daemon, *args], record
    finally:
        config_path.chmod(0o600)
    assert profiles == set(config_path.parent.glob('*.config.toml'))
    assert config_path.read_bytes() == original and config_path.stat().st_ino == inode
    print('passed: Codex supplies workspace trust without writing settings or profiles', flush=True)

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
    launcher = config['cases']['all']['launchers']['claude']
    profile = HOME / '.claude.json'
    original = profile.read_bytes()
    for mode in ([], ['--no-sandbox']):
        for args in (['auth', 'status'], ['mcp', 'list'], ['auth', '--help']):
            _, records = invoke(launcher, [*mode, '--', *args])
            assert len(records) == 1 and not records[0]['trusted'], records
            assert not stamp.exists() and profile.read_bytes() == original
    stamp.write_text(f'fixture-1 {int(time.time())}\n')
    _, records = invoke(launcher, ['--online', 'resume'],
                        environ=dict(env, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC='1'))
    assert len(records) == 1 and 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' not in records[0]['env'], records
    assert records[0]['argv'] == [FLAGS['claude'], 'resume'], records
    stamp.unlink()
    _, records = invoke(launcher, ['--refresh', 'resume', 'check-refresh'])
    assert not stamp.exists() and (HOME / '.claude.json').read_bytes() == original
    assert len(records) == 2, records
    assert records[0]['argv'] == ['-p', '/model', '--strict-mcp-config', '--settings', '{"disableAllHooks":true}'], records
    assert records[0]['cwd'] == str(HOME), records
    assert records[0]['env'].get('DISABLE_AUTOUPDATER') == '1', records
    assert 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' not in records[0]['env'], records
    assert records[1]['argv'] == [FLAGS['claude'], 'resume', 'check-refresh'], records
    _, records = invoke(launcher, ['resume'])
    assert len(records) == 1 and not stamp.exists()
    host = config['cases']['unsandboxed']['launchers']['claude']
    stamp.write_text('fixture-1 0\n')
    started = int(time.time())
    _, records = invoke(host, ['resume'])
    assert len(records) == 2 and records[0]['argv'][:2] == ['-p', '/model'], records
    previous_stamp = stamp.read_text()
    version, refreshed = previous_stamp.split()
    assert version == 'fixture-1' and started <= int(refreshed) <= int(time.time())
    _, records = invoke(host, ['resume'])
    assert len(records) == 1 and stamp.read_text() == previous_stamp, records
    (WORK / 'fail-refresh').touch()
    result, records = invoke(launcher, ['--refresh', 'resume'])
    assert len(records) == 2 and 'refresh failed' in result.stderr, (result.stderr, records)
    assert not stamp.with_name('yolo-refresh.next').exists()
    assert stamp.read_text() == previous_stamp, 'failed refresh replaced the cache stamp'
    print('passed: Claude online mode, model refresh, cached startup and failed-refresh fallback', flush=True)
