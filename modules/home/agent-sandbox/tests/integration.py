import os
import errno
import fcntl
from pathlib import Path
import pty
import select
import signal
import socket
import struct
import subprocess
import sys
import termios
import time


def run(*args, **kwargs):
    try:
        return subprocess.run(*args, timeout=20, **kwargs)
    except subprocess.TimeoutExpired as error:
        if error.stderr:
            sys.stderr.write(error.stderr.decode(errors="replace"))
        raise


# Only synthetic values; no ambient host credentials enter these fixtures.
os.environ.update(
    HOST_SECRET="unrelated-secret", DISPLAY=":0", WAYLAND_DISPLAY="wayland-0",
    XAUTHORITY="/home/tester/.Xauthority", GNUPGHOME="/home/tester/Custom GPG",
    GPG_TTY="/dev/host-device", SSH_AGENT_PID="1234", TMUX="/tmp/tmux/default",
    TMUX_PANE="%1", DBUS_SYSTEM_BUS_ADDRESS="unix:path=/run/dbus/system_bus_socket",
    PULSE_SERVER="unix:/run/other-service/socket", PYTHONPATH="/host/python",
    NODE_OPTIONS="--trace-warnings", OPENAI_API_KEY="fixture-openai",
    ANTHROPIC_API_KEY="fixture-anthropic", PROFILE_VALUE="profile value",
    EXPLICIT_VALUE="two words; $(false)\nsecond line", TERM="xterm-256color",
    EDITOR="nvim", VISUAL="nvim -f",
)

runtime = Path(os.environ["XDG_RUNTIME_DIR"])
(runtime / "allowed").mkdir(parents=True)
(runtime / "allowed/marker").write_text("allowed\n")
Path("/tmp/host-marker").write_text("host\n")
sockets = []
for path in [
    Path("/tmp/ssh-advertised/agent"),
    Path("/tmp/ssh-unadvertised/agent"),
    Path(f"/tmp/tmux-{os.getuid()}/default"),
    Path("/tmp/.X11-unix/X0"),
    Path("/run/dbus/system_bus_socket"),
    Path("/run/pcscd/pcscd.comm"),
    Path("/run/other-service/socket"),
    Path("/nix/var/nix/daemon-socket/socket"),
    runtime / "agent",
    runtime / "systemd/private",
]:
    path.parent.mkdir(parents=True, exist_ok=True)
    sock = socket.socket(socket.AF_UNIX)
    sock.bind(str(path))
    sock.listen()
    sockets.append(sock)

wrapper = sys.argv[1]
run(["@seccompProbe@", "baseline"], check=True)

# Use /dev/null so builders need no VM or graphics devices.
devices = {
    "--kvm": "/dev/kvm",
    "--tun": "/dev/net/tun",
    "--vsock": "/dev/vhost-vsock",
    "--gpu": "/dev/dri/renderD128",
}
for flag, path in devices.items():
    device = Path(path)
    device.parent.mkdir(exist_ok=True)
    assert not device.exists()
    for regular_file in (False, True):
        if regular_file:
            device.touch()
        result = run([wrapper, flag, "--", "true"], capture_output=True, text=True)
        assert result.returncode != 0 and f"{flag} requires a host {path} character device" in result.stderr, result
    device.unlink()
    device.symlink_to("/dev/null")

Path("/dev/dri/card0").symlink_to("/dev/null")
Path("/dev/dri/renderD129").symlink_to("/dev/null")
icds = Path("/run/opengl-driver/share/vulkan/icd.d")
icds.mkdir(parents=True)
(icds / "fixture.json").write_text("fixture")
# /dev/null has major 1 and minor 3. libdrm uses these numbers for discovery.
gpu = Path("/sys/dev/char/1:3/device")
(gpu / "drm").mkdir(parents=True)
(gpu / "subsystem").symlink_to("/sys/bus/pci")
(gpu / "uevent").write_text("PCI_SLOT_NAME=0000:00:02.0\n")
for flag, path in devices.items():
    run([wrapper, flag, "--", sys.executable, "-c", """
import ctypes
import os
from pathlib import Path
import sys

device, *hidden = sys.argv[1:]
assert os.stat(device).st_rdev == os.stat("/dev/null").st_rdev
fd = os.open(device, os.O_RDWR)
os.write(fd, b"fixture")
os.close(fd)
for name in hidden:
    assert not Path(name).exists(), name
icd = Path("/run/opengl-driver/share/vulkan/icd.d/fixture.json")
if device.startswith("/dev/dri/"):
    assert icd.read_text() == "fixture"
    assert ctypes.CDLL("@libdrm@").drmGetDevices2(0, None, 0) == 1
    for target in (icd, Path("/sys/dev/char/1:3/device/uevent")):
        assert os.statvfs(target).f_flag & os.ST_RDONLY
else:
    assert not icd.exists() and not Path("/sys").exists()
""", path, *(other for other in devices.values() if other != path),
         "/dev/host-device", "/dev/dri/card0", "/dev/dri/renderD129"], check=True)
# Private network tests below require a host without TUN.
Path("/dev/net/tun").unlink()
print("passed: opt-in device forwarding and unavailable device errors", flush=True)

# A generic command does not inherit either agent's state or extra grants.
run([
    wrapper, "--", sys.executable, "-c",
    "from pathlib import Path; import sys, os; "
    "assert sys.argv[1:] == ['two words', '--literal']; "
    "assert not Path('/home/tester/.codex/auth').exists(); "
    "assert not Path('/home/tester/.claude/auth').exists(); "
    "assert not Path('/home/tester/Reference notes/marker').exists(); "
    "assert all(not Path(name).exists() for name in ('/dev/kvm', '/dev/vhost-vsock', '/dev/dri', '/run/opengl-driver', '/sys')); "
    "assert 'PROFILE_VALUE' not in os.environ; "
    "assert 'HOST_SECRET' not in os.environ; "
    "Path('generic-result').write_text('edited')",
    "two words", "--literal",
], check=True)
assert Path('/home/tester/Work/generic-result').read_text() == 'edited'

# Nested Bubblewrap needs a real pivot_root. The outer sandbox still applies.
run([wrapper, "--no-syd", "--", sys.executable, "-c", """
from pathlib import Path
import subprocess
assert Path('/proc/1/comm').read_text().strip() == 'bwrap'
assert Path('/proc/1/environ').read_bytes() == b''
subprocess.run(['@seccompProbe@'], check=True)
subprocess.run(['@bwrap@', '--ro-bind', '/', '/', '--unshare-pid', '--', '@bash@', '-c', 'true'], check=True)
"""], check=True)

# NixOS CA bundles use an intermediate /etc/static path. TLS clients must
# be able to load both conventional names without exposing the rest of it.
run([
    wrapper, "--", sys.executable, "-c",
    "from pathlib import Path; import ssl; "
    "assert not Path('/etc/static/unrelated-secret').exists(); "
    "assert all(ssl.create_default_context(cafile='/etc/ssl/certs/' + name).get_ca_certs() "
    "for name in ('ca-bundle.crt', 'ca-certificates.crt'))",
], check=True)

for args in [[], ["--"], ["--profile", "codex"], ["--profile", "missing", "--", "true"]]:
    result = run([wrapper, *args], capture_output=True)
    assert result.returncode != 0, args

for agent in ["claude", "codex"]:
    launch = [wrapper, "--profile", agent]
    for advertised in [True, False]:
        env = dict(os.environ, TMPDIR="/tmp/missing-host-subdirectory", TEST_AGENT=agent)
        if advertised:
            env["SSH_AUTH_SOCK"] = "/tmp/ssh-advertised/agent"
        else:
            env.pop("SSH_AUTH_SOCK", None)
        completed = run([
            *launch,
            "--ro", "~/Extra reference", "--rw", "~/Extra output",
            "--rw", "~/Work/locked", "--ro", "~/Work/locked",
            "--env", "TEST_AGENT", "--env", "EXPLICIT_VALUE", "--env", "TMPDIR",
            "--", "@probe@",
        ], env=env, capture_output=True, text=True)
        if completed.returncode:
            sys.stderr.write(completed.stdout + completed.stderr)
            completed.check_returncode()
        assert "WARNING" not in completed.stderr
        assert Path("/tmp/host-marker").read_text() == "host\n"
        assert Path("/home/tester/Work/result").read_text() == "edited\n"
        assert Path("/home/tester/.ssh/secret").read_text() == "secret\n"
        assert Path("/home/tester/.local/share/fish/fish_history").read_text() == "history\n"
        assert Path("/home/tester/.config/fish/config.fish").read_text() == "config\n"
        assert not Path("/home/tester/.bashrc").exists()
        assert not Path("/home/tester/.gnupg/sandbox-marker").exists()
        assert Path("/home/tester/.gnupg/private-keys-v1.d/secret.key").read_text() == "private-key-fixture\n"
        assert Path("/home/tester/Custom GPG/secret.key").read_text() == "custom-key-fixture\n"
        assert Path("/home/tester/Shared code/result").read_text() == "edited\n"
        assert Path("/home/tester/Extra output/result").read_text() == "edited\n"
        for name in ("service", "timer"):
            assert not Path(f"/home/tester/.config/systemd/user/probe.{name}").exists()
        assert not Path("/home/tester/.local/share/nix/probe").exists()
        session, = Path(f"/home/tester/.{agent}/sessions").glob("*/probe-session")
        assert session.read_text() == "session\n"
        if Path("/persist").exists():
            assert Path("/persist/home/tester/Work/result").read_text() == "edited\n"
            assert Path("/persist/system-state").read_text() == "system\n"
        assert not list(Path("/tmp").glob("*-dbus-proxy.*")), "proxy cleanup failed"
        print(f"passed: {agent} profile, SSH_AUTH_SOCK advertised={advertised}", flush=True)

    # Selecting a workspace must not also expose the launch directory.
    run([
        *launch, "--workspace", "/home/tester/Other workspace", "--",
        sys.executable, "-c",
        "from pathlib import Path; "
        "assert not Path('/home/tester/Work/result').exists(); "
        "Path('selected').write_text('edited')",
    ], check=True)
    assert Path("/home/tester/Other workspace/selected").read_text() == "edited"

    # The control must run before an absent marker can prove rejection.
    marker = Path("/home/tester/Work/rejected-command")
    command = [sys.executable, "-c",
               "from pathlib import Path; import sys; Path(sys.argv[1]).touch()", str(marker)]
    run([*launch, "--", *command], check=True)
    assert marker.exists()
    marker.unlink()
    for args, message in [
        (["--workspace", "/"], "refusing broad filesystem grant: /"),
        (["--workspace", "/home/tester"], "refusing broad filesystem grant: /home/tester"),
        (["--rw", "/persist"], "refusing broad filesystem grant: /persist" if Path("/persist").exists()
         else "path does not exist: /persist"),
        (["--ro", "/home/tester/root-link"], "refusing broad filesystem grant: /home/tester/root-link"),
        (["--rw", "/home/tester/does-not-exist"], "path does not exist: /home/tester/does-not-exist"),
        (["--rw", "outside"], "grant crosses a symlink"),
        (["--ro", "outside"], "grant crosses a symlink"),
        (["--env", "SYD_LOG"], "cannot pass SYD_LOG"),
        (["--env", "LD_PRELOAD"], "cannot pass LD_PRELOAD"),
        (["--ro"], "incorrect number of values for `--ro"),
        (["--env", "INVALID=VALUE"], "invalid environment variable name: INVALID=VALUE"),
        (["--env", "BAD-NAME"], "invalid environment variable name: BAD-NAME"),
    ]:
        result = run([*launch, *args, "--", *command], capture_output=True, text=True)
        assert result.returncode == 1 and message in result.stderr, (args, result)
        assert not marker.exists(), args

    # Optional built-in mounts also reject symlinks to a broad host root.
    git_config = Path("/home/tester/.config/git")
    git_config.symlink_to("/")
    try:
        result = run([*launch, "--", "true"], capture_output=True, text=True)
        assert result.returncode != 0
        assert "refusing broad filesystem grant" in result.stderr
    finally:
        git_config.unlink()

    # Hidden paths are empty inside, and unchanged outside.
    hidden_dir = Path("/home/tester/Work/hidden-dir")
    hidden_dir.mkdir(exist_ok=True)
    (hidden_dir / "secret").write_text("secret\n")
    hidden_file = Path("/home/tester/Work/hidden-file")
    hidden_file.write_text("secret\n")
    run([
        *launch, "--hide", "~/Work/hidden-dir", "--hide", "hidden-file", "--",
        sys.executable, "-c",
        "from pathlib import Path; "
        f"assert list(Path({str(hidden_dir)!r}).iterdir()) == []; "
        f"assert Path({str(hidden_file)!r}).read_text() == ''",
    ], check=True)
    assert (hidden_dir / "secret").read_text() == "secret\n"
    # Hiding wins over the other mounts of the same path: a read-only grant,
    # and the read-only Git metadata that the launcher adds itself.
    repository = Path("/home/tester/Work/hidden-repo")
    (repository / ".git").mkdir(parents=True, exist_ok=True)
    (repository / ".git/config").write_text("[core]\n")
    run([
        *launch, "--ro", str(hidden_file), "--hide", str(hidden_file),
        "--rw", str(repository), "--hide", str(repository / ".git"), "--",
        sys.executable, "-c",
        "from pathlib import Path; "
        f"assert Path({str(hidden_file)!r}).read_text() == ''; "
        f"assert list(Path({str(repository / '.git')!r}).iterdir()) == []",
    ], check=True)
    for args in [["--hide", "relative"], ["--hide", "/home/tester/Work/does-not-exist"]]:
        result = run([*launch, *args, "--", "true"], capture_output=True)
        assert result.returncode != 0, args

    # Without a usable tun device, a private network fails at once instead of
    # using the host network.
    try:
        os.close(os.open("/dev/net/tun", os.O_RDWR))
        usable_tun = True
    except OSError:
        usable_tun = False
    if not usable_tun:
        result = run([*launch, "--network", "private", "--", "true"], capture_output=True, text=True)
        assert result.returncode != 0
        assert "/dev/net/tun" in result.stderr
    result = run([*launch, "--network", "invalid", "--", "true"],
                 capture_output=True, text=True)
    assert result.returncode != 0 and "must be private, internet or host" in result.stderr

    help_result = run([wrapper, "--help"], capture_output=True, text=True, check=True)
    for option in ["--profile", "--workspace", "--ro", "--rw", "--env", "--no-syd", "--git-write", *devices, "--docker", "--journal",
                   "--hide", "--network"]:
        assert option in help_result.stdout + help_result.stderr

    print(f"passed: {agent} workspace selection and invalid grants", flush=True)
print("passed: generic command and required command", flush=True)

# The sandbox preserves successful and failed command status and cleans up.
for code in [0, 23]:
    result = run([wrapper, "--", sys.executable, "-c", f"raise SystemExit({code})"], capture_output=True)
    assert result.returncode == code, result.stderr
    assert not list(Path("/tmp").glob("*-dbus-proxy.*"))
result = run([wrapper, "--", "/missing-command"], capture_output=True)
assert result.returncode != 0
assert not list(Path("/tmp").glob("*-dbus-proxy.*"))

# Shell startup injection settings can exist in the caller but must not be
# forwarded to shells started inside the sandbox. This fixture is inert.
startup = Path("/home/tester/Work/startup.sh")
startup.write_text("export STARTUP_WAS_READ=1\n")
result = run([
    wrapper, "--", "@bash@", "-c",
    'test -z "${BASH_ENV+x}" && test -z "${ENV+x}" && test -z "${STARTUP_WAS_READ+x}"',
], env=dict(os.environ, BASH_ENV=str(startup), ENV=str(startup)), capture_output=True)
assert result.returncode == 0, result.stderr

# Syd must deny the link. Show the diagnostic only if the command fails.
link_probe = """
import os, sys
assert 'SYD_LOG_FD' not in os.environ
with open('/tmp/source', 'w') as source:
    os.fchmod(source.fileno(), 0o400)
try:
    os.link('/tmp/source', '/tmp/link')
except PermissionError:
    print('link denied', file=sys.stderr)
    sys.exit(int(sys.argv[1]))
raise AssertionError('Syd permitted a hardlink to a read-only file')
"""
for code in (0, 23):
    master, slave = pty.openpty()
    try:
        result = run([wrapper, "--", "@python@", "-c", link_probe, str(code)], stderr=slave)
        assert result.returncode == code, result
        os.set_blocking(master, False)
        output = os.read(master, 65536)
        assert b"link denied" in output, output
        assert (b"trusted_hardlinks" in output) == bool(code), output
    finally:
        os.close(slave)
        os.close(master)

# Exercise a real PTY, including raw input, window-size ioctls and a resize
# after start. The child retains the caller's controlling terminal, so it
# receives SIGWINCH, while dangerous operations on it and the inherited
# process group remain blocked.
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 35, 100, 0, 0))
terminal_program = '''
import errno, fcntl, os, signal, struct, termios, time, tty
assert all(os.isatty(fd) for fd in (0, 1, 2))
assert os.get_terminal_size(0).columns == 100
resized = []
signal.signal(signal.SIGWINCH, lambda *_: resized.append(os.get_terminal_size(0).columns))
assert int(open('/proc/self/stat').read().split(') ', 1)[1].split()[4]) != 0
for request, argument in (
    (termios.TIOCSTI, b'x'),
    (termios.TIOCSPGRP, struct.pack('i', os.getpgrp())),
):
    try:
        fcntl.ioctl(0, request, argument)
    except OSError as error:
        assert error.errno == errno.ENOTTY, error
    else:
        raise AssertionError(f'terminal ioctl {request:#x} was allowed')
for operation, expected in (
    (lambda: os.kill(0, 0), errno.EPERM),
    (lambda: os.setpriority(os.PRIO_PGRP, 0, 0), errno.ENOSYS),
):
    try:
        operation()
    except OSError as error:
        assert error.errno == expected, error
    else:
        raise AssertionError('inherited process-group operation was allowed')
saved = termios.tcgetattr(0)
try:
    tty.setraw(0)
    print('terminal-ready', flush=True)
    assert os.read(0, 1) == b'q'
    deadline = time.monotonic() + 5
    while not resized and time.monotonic() < deadline:
        time.sleep(0.05)
    assert resized == [120], resized
finally:
    termios.tcsetattr(0, termios.TCSANOW, saved)
print('terminal-passed', flush=True)
'''
def controlling_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)

proc = subprocess.Popen(
    [wrapper, "--", "@python@", "-c", terminal_program],
    stdin=slave, stdout=slave, stderr=slave, preexec_fn=controlling_terminal,
)
os.close(slave)
output = b""
sent = False
try:
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        # Read the exit state before the select. Output written before the
        # exit is then readable in this select.
        exited = proc.poll() is not None
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            try:
                chunk = os.read(master, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not chunk:
                break
            output += chunk
            if b"terminal-ready" in output and not sent:
                # Resize first. The keystroke marks the point where the child
                # expects the new width.
                fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
                os.write(master, b"q")
                sent = True
        elif exited:
            break
    assert proc.wait(timeout=2) == 0, output
    assert b"terminal-passed" in output, output
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    os.close(master)
assert not list(Path("/tmp").glob("*-dbus-proxy.*"))
print("passed: exit status, shell environment and interactive terminal", flush=True)

# Ctrl-C in a canonical terminal must end the command and its proxy. Do not
# leave a command waiting after the user exits.
master, slave = pty.openpty()
proc = subprocess.Popen(
    [wrapper, "--", "@python@", "-c", "import time; print('interrupt-ready', flush=True); time.sleep(60)"],
    stdin=slave, stdout=slave, stderr=slave, preexec_fn=controlling_terminal,
)
os.close(slave)
output = b""
try:
    deadline = time.monotonic() + 20
    while b"interrupt-ready" not in output and time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            output += os.read(master, 65536)
    assert b"interrupt-ready" in output, output
    os.write(master, b"\x03")
    assert proc.wait(timeout=3) in (130, -signal.SIGINT), output
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    os.close(master)
assert not list(Path("/tmp").glob("*-dbus-proxy.*"))
print("passed: terminal interrupt and cleanup", flush=True)

# Failure to install the filter must prevent the requested command from
# executing, rather than silently losing a layer of protection.
marker = Path("/home/tester/Work/should-not-run")
with open("@unavailableSeccomp@", "rb") as policy:
    result = run([
        "@bwrap@", "--bind", "/", "/", "--dev", "/dev",
        "--seccomp", str(policy.fileno()), "--",
        wrapper, "--", "@python@", "-c", f"from pathlib import Path; Path({str(marker)!r}).touch()",
    ], pass_fds=(policy.fileno(),), capture_output=True, text=True)
assert result.returncode != 0
assert "SECCOMP" in result.stderr, result.stderr
assert not marker.exists()
assert not list(Path("/tmp").glob("*-dbus-proxy.*"))
print("passed: unavailable seccomp fails closed", flush=True)

# Synthetic session services prove the proxy admits configured names and
# denies an existing service outside the allowlist.
def bus_call(name):
    return [
        "@dbusSend@", "--session", "--print-reply", "--reply-timeout=2000",
        f"--dest={name}", "/org/example/Test", "org.example.Test.Ping",
    ]

services = []
try:
    for name in ["org.example.Allowed", "org.example.Hidden"]:
        services.append(subprocess.Popen(["@dbusTestTool@", "echo", "--session", f"--name={name}"]))
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            result = run(bus_call(name), capture_output=True)
            if result.returncode == 0:
                break
            time.sleep(0.05)
        assert result.returncode == 0, result.stderr
    for agent in ["codex", "claude"]:
        result = run([wrapper, "--profile", agent, "--", *bus_call("org.example.Allowed")], capture_output=True)
        assert result.returncode == 0, result.stderr
        result = run([wrapper, "--profile", agent, "--", *bus_call("org.example.Hidden")], capture_output=True)
        assert result.returncode != 0
finally:
    for service in services:
        service.terminate()
        service.wait(timeout=5)
assert not list(Path("/tmp").glob("*-dbus-proxy.*"))
print("passed: session bus allowlist", flush=True)

# Extra descriptors must not provide access to an otherwise hidden file.
with open("/home/tester/Unrelated/secret", "rb") as secret:
    result = run([
        wrapper, "--", "@python@", "-c",
        "import os; from pathlib import Path; "
        "assert all('Unrelated/secret' not in os.readlink(p) "
        "for p in Path('/proc/self/fd').iterdir() if p.exists())",
    ], pass_fds=(secret.fileno(),), capture_output=True)
assert result.returncode == 0, result.stderr
print("passed: inherited descriptors closed", flush=True)

subprocess.run([sys.executable, "@accountTests@", wrapper], check=True, timeout=60)
# The metadata suite starts many sandboxes. Allow time for concurrent CI builds.
subprocess.run([sys.executable, "@metadataTests@", wrapper], check=True, timeout=300)
subprocess.run([sys.executable, "@direnvTests@", wrapper], check=True, timeout=120)
subprocess.run([sys.executable, "@dockerTests@", wrapper], check=True, timeout=60)
subprocess.run([sys.executable, "@journalTests@", wrapper], check=True, timeout=60)
