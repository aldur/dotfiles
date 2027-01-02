import errno
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import termios
import time


HOME = Path('/home/tester')
WORK = HOME / 'Work'
BIN = HOME / '.nix-profile/bin'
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


class RawTerminal:
    """Drive a PTY and answer terminal probes."""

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
        self.output = b''
        self.scan = b''

    def send(self, data):
        os.write(self.master, data)

    def pump(self, timeout=0.1):
        if not select.select([self.master], [], [], timeout)[0]:
            return
        try:
            chunk = os.read(self.master, 65536)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            return
        self.output = (self.output + chunk)[-16000:]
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
        return chunk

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


class Terminal(RawTerminal):
    """Interpret incremental redraws and retain failure output."""

    def __init__(self, command, env):
        import pyte
        super().__init__(command, env)
        self.screen = pyte.Screen(140, 40)
        self.stream = pyte.ByteStream(self.screen)

    def pump(self):
        chunk = super().pump()
        if chunk:
            self.stream.feed(chunk)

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
