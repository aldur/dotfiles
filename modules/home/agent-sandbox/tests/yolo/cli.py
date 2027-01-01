from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import signal
import subprocess
import sys
import termios
from threading import Event, Thread
import time

from common import BIN, HOME, Terminal, WORK, executable, run, wait_ready


def codex_refresh(launcher, interrupt, *args):
    import base64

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
    refreshed = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
    auth.write_text(json.dumps(dict(auth_mode='chatgpt', last_refresh=refreshed,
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
                launch = [*prefix, *args]
                if interrupt == 'redirect':
                    launch = ['/bin/bash', '-c', 'exec "$@" </dev/null', 'fixture', *launch]
                terminal = Terminal(launch, env)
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
                saved = json.loads(auth.read_text())
                assert saved['tokens']['refresh_token'] == 'next'
            finally:
                server.shutdown()
    finally:
        auth.write_bytes(previous)
    print(f'passed: Codex login survives {interrupt}', flush=True)


def agy_bell(launcher):
    replies = iter([
        {'functionCall': {'name': 'ask_question', 'args': {
            'questions': [{'question': 'Pick one', 'options': ['red', 'blue']}],
        }}},
        {'functionCall': {'name': 'run_command', 'args': {
            'CommandLine': 'touch started; while [ ! -f release ]; do sleep 0.1; done',
            'WaitMsBeforeAsync': 500, 'toolSummary': 'Wait for release',
        }}},
        {'text': 'Waiting for task.'},
        {'text': 'Task finished.'},
        {'text': 'Conversation resumed.'},
    ])

    class Gemini(BaseHTTPRequestHandler):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            # The CLI also asks for a conversation title.
            part = next(replies) if request.get('tools') else {'text': 'Bell test'}
            response = {'candidates': [{'content': {'role': 'model', 'parts': [part]},
                                        'finishReason': 'STOP'}]}
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            self.wfile.write(f'data: {json.dumps(response)}\n\n'.encode())

    with ThreadingHTTPServer(('127.0.0.1', 0), Gemini) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        env = dict(os.environ, GEMINI_API_KEY='fixture',
                   GOOGLE_GEMINI_BASE_URL=f'http://127.0.0.1:{server.server_port}')
        command = [launcher, '--env', 'GEMINI_API_KEY', '--env', 'GOOGLE_GEMINI_BASE_URL',
                   '--', '--settings', '{"modelProvider":"gemini"}']
        tty = Terminal([*command, '-i', 'test'], env)

        def bells():
            # Terminal title and color queries also end with BEL.
            return re.sub(rb'\x1b\][^\x07\x1b]*\x07', b'', tty.output).count(b'\x07')

        try:
            tty.until(lambda: 'Question 1/1' in tty.text() and bells() == 1, 'missing question bell')
            tty.output = b''
            tty.send(b'1')
            tty.until(lambda: 'Waiting for task.' in tty.text(), 'background task did not start')
            assert (WORK / 'started').exists(), tty.text()
            assert bells() == 0, 'bell while the task was running'
            (WORK / 'release').touch()
            tty.until(lambda: 'Task finished.' in tty.text() and bells() == 1, 'missing completion bell')
        finally:
            tty.close()
        tty = Terminal([*command, '--continue', '-i', 'continue'], env)
        try:
            tty.until(lambda: 'Conversation resumed.' in tty.text(), 'Antigravity could not resume')
        finally:
            tty.close()
    print('passed: Antigravity bells and conversation resume', flush=True)


def cli(config, kind):
    if kind == 'agy':
        return agy_bell(config['cases']['all']['launchers'][kind])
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
    launcher = config['cases']['all']['launchers'][kind]
    if kind == 'claude':
        version = run([config['native']['claude'], '--version']).stdout.split()[0]
        (HOME / '.claude/yolo-refresh').write_text(f'{version} {int(time.time())}\n')
    version = run([launcher, '--version']).stdout.strip()
    print(f'testing real {kind}-yolo: {version}', flush=True)
    if kind == 'codex':
        codex_refresh(launcher, 'Ctrl-C')
        codex_refresh(launcher, 'redirect', 'app-server', '--print-startup-config')
        codex_refresh(launcher, 'stall')
        codex_refresh(launcher, 'hangup', 'features', 'list')
        codex_refresh(launcher, 'retry')
        codex_refresh(launcher, 'hangup', '-C', str(WORK), '-m', 'gpt-5')
        codex_refresh(launcher, 'shell', 'fixture prompt')
        sandbox = [config['sandbox'], '--network', 'host', '--profile', 'codex', '--']
        (HOME / '.codex/auth.json').unlink()
        run([launcher, 'login', '--with-api-key'], input='sk-fixture-first')
        assert json.loads((HOME / '.codex/auth.json').read_text())['OPENAI_API_KEY'] == 'sk-fixture-first'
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
        saved = json.loads((HOME / '.codex/auth.json').read_text())
        assert saved['OPENAI_API_KEY'] == 'sk-fixture-no-network'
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
        host_settings = json.loads((HOME / '.claude.json').read_text())
        assert not host_settings.get('projects', {}).get(str(WORK), {}).get('hasTrustDialogAccepted')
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
        assert not login.exists() or 'claudeAiOauth' not in json.loads(login.read_text())
        print('passed: Claude logout clears the host login', flush=True)
