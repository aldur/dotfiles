"""Run inside the sandbox; all host endpoints belong to the outer fixture."""
import errno
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


if os.environ["TEST_AGENT"] == "claude":
    profile = Path(os.environ["CLAUDE_CONFIG_DIR"]) / ".claude.json"
    assert json.loads(profile.read_text())["declared"] is True

# Syd hides the supervisor's environment.
try:
    Path("/proc/1/environ").read_bytes()
except PermissionError:
    pass
else:
    raise AssertionError("Syd exposed the supervisor environment")

for name in (
    "HOST_SECRET", "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "GPG_TTY",
    "SSH_AUTH_SOCK", "SSH_AGENT_PID", "TMUX",
    "DBUS_SYSTEM_BUS_ADDRESS", "PULSE_SERVER", "BASH_ENV", "ENV",
    "PYTHONPATH", "NODE_OPTIONS", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
):
    assert name not in os.environ, name
assert os.environ["EXPLICIT_VALUE"] == "two words; $(false)\nsecond line"
assert os.environ["PROFILE_VALUE"] == "profile value"
assert os.environ["TERM"] == "xterm-256color"
assert os.environ["TMUX_PANE"] == "%1"
assert os.environ["TMUX_TMPDIR"] == "/dev/null"
assert os.environ["EDITOR"] == "nvim"
assert os.environ["VISUAL"] == "nvim -f"
assert os.environ["TMPDIR"] == "/tmp"

for name in (
    "/run/dbus/system_bus_socket", "/run/pcscd/pcscd.comm",
    "/tmp/.X11-unix/X0", "/tmp/ssh-advertised/agent",
    "/tmp/ssh-unadvertised/agent", "/run/other-service/socket",
):
    assert not Path(name).exists(), name
    with socket.socket(socket.AF_UNIX) as client:
        try:
            client.connect(name)
        except OSError as error:
            assert error.errno == errno.ENOENT, (name, error)
        else:
            raise AssertionError(f"host socket reachable: {name}")
assert not (Path(os.environ["XDG_RUNTIME_DIR"]) / "systemd/private").exists()
for relative in (".config/systemd/user/probe.service", ".config/systemd/user/probe.timer",
                 ".local/share/nix/probe"):
    marker = Path.home() / relative
    marker.parent.mkdir(parents=True, exist_ok=True)
    marker.touch(exist_ok=False)
assert not Path("/dev/host-device").exists()
assert not Path("/dev/dri").exists()
assert not Path("/sys").exists()
assert Path("/dev/null").is_char_device()
assert Path("/dev/urandom").is_char_device()
assert len(os.urandom(16)) == 16

# GPG may start a new agent, but its home must be private and usable.
gnupg = Path(os.environ["GNUPGHOME"])
assert gnupg == Path.home() / ".gnupg"
assert gnupg.stat().st_mode & 0o777 == 0o700
assert not (gnupg / "private-keys-v1.d/secret.key").exists()
assert not (Path.home() / "Custom GPG/secret.key").exists()
run("@gpg@", "--batch", "--list-keys", capture_output=True)
(gnupg / "sandbox-marker").write_text("ephemeral")

status = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines())
assert status["NoNewPrivs"].strip() == "1"
assert status["Seccomp"].strip() == "2"
for field in ("CapEff", "CapPrm", "CapInh", "CapAmb"):
    assert int(status[field], 16) == 0, field
# This fixture has no terminal. The PTY integration test below verifies the
# intentionally retained controlling terminal.
assert int(Path("/proc/self/stat").read_text().split(") ", 1)[1].split()[4]) == 0
run("@seccompProbe@", "syd")
# A grandchild must inherit the filter too.
run("@bash@", "-c", 'exec "$1" syd', "probe", "@seccompProbe@")

run("@bash@", "-c", "printf hello | cat > pipe-result")
assert Path("pipe-result").read_text() == "hello"

assert not Path("/nix/var/nix/daemon-socket/socket").exists()
assert os.environ.get("NIX_REMOTE") != "daemon"

# One process with five threads must count as one crash.
crash = """
import os, signal, threading
for _ in range(4):
    threading.Thread(target=threading.Event().wait).start()
os.kill(os.getpid(), signal.SIGKILL)
"""
for _ in range(5):
    result = subprocess.run([sys.executable, "-c", crash])
    assert result.returncode == -signal.SIGKILL, result
try:
    run(sys.executable, "-V")
except PermissionError:
    pass
else:
    raise AssertionError("SegvGuard permitted a sixth execution")
