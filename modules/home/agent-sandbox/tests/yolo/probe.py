import json, os, socket, sys, tomllib
from pathlib import Path
trust = None
if Path(sys.argv[0]).name == 'codex' and '--config' in sys.argv[1:4]:
    i = sys.argv.index('--config')
    trust = tomllib.loads(sys.argv[i + 1])['projects']
    del sys.argv[i:i+2]
    if not (Path.home() / 'host-only').exists():
        assert sys.argv.pop(i) == '--dangerously-bypass-hook-trust'
        if sys.argv[i:i+1] == ['--profile=sandbox']:
            assert (Path.home() / '.codex/sandbox.config.toml').read_text() == ''
            sys.argv.pop(i)
if sys.argv[1:] == ['--version']:
    print('fixture-1')
    raise SystemExit(0)
record = {'argv': sys.argv[1:], 'env': dict(os.environ), 'cwd': os.getcwd(),
          'trust': trust,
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
if '--profile=custom' in sys.argv:
    assert not (Path.home() / '.codex/custom.config.toml').exists()
if '--print-startup-config' in sys.argv:
    Path('/tmp/codex-login-check').touch()
if 'check-startup' in sys.argv:
    import signal
    assert Path('/tmp/codex-login-check').exists(), 'login check used a different sandbox'
    assert not signal.pthread_sigmask(signal.SIG_BLOCK, set()) & {signal.SIGHUP, signal.SIGINT}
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
    stream.write(json.dumps(record) + '\n')
if Path(sys.argv[0]).name == 'claude' and '-p' in sys.argv:
    login = Path(os.environ.get('CLAUDE_SECURESTORAGE_CONFIG_DIR', state.parent)) / '.credentials.json'
    if login.is_file() and 'claudeAiOauth' in json.loads(login.read_text()):
        import time
        time.sleep(0.5)
        replacement = login.with_suffix('.tmp')
        replacement.write_text(json.dumps({'claudeAiOauth': {'accessToken': 'next', 'refreshToken': 'rotated',
                                                             'expiresAt': int(time.time() + 3600) * 1000}}))
        replacement.replace(login)
    if Path('/home/tester/Work/fail-refresh').exists():
        raise SystemExit(1)
    state.write_text(json.dumps({**json.loads(state.read_text()), 'modelCache': 'fresh'}))
    raise SystemExit(0)
if 'check-refresh' in sys.argv:
    assert json.loads(state.read_text()).get('modelCache') == 'fresh', 'missing model cache'
print(json.dumps(record))
raise SystemExit(23 if 'exit-23' in sys.argv else 0)
