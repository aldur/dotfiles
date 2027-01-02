"""Exercise private networking against local fixtures in a disposable VM."""

import faulthandler
import http.client
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import runpy
import shutil
import signal
import socket
from socketserver import UnixStreamServer
import subprocess
import sys
from threading import Barrier, Thread
import time
from unittest.mock import patch
from urllib.request import urlopen


def wait_for(predicate):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise AssertionError("condition did not become true")


def check_resolver(path):
    network = runpy.run_path(path)
    resolver = network["resolver"]
    lookups = Barrier(2, timeout=5)

    def lookup(name, port, *, type):
        lookups.wait()
        return [(socket.AF_INET, type, 6, "", ("10.1.2.3", port))]

    with patch.object(socket, "getaddrinfo", side_effect=lookup) as resolve:
        _, hosts = network["endpoints"](["one.test", "one.test", "two.test"])
        assert hosts == "10.1.2.3 one.test\n10.1.2.3 two.test\n"
        assert resolve.call_count == 2
    with patch.object(socket, "getaddrinfo", side_effect=socket.gaierror()):
        try:
            network["endpoints"](["missing.test", "other.test"], explicit=True)
        except SystemExit as error:
            assert "cannot resolve --allow-host" in str(error)
        else:
            raise AssertionError("unresolved explicit host was accepted")
    text, args = resolver(
        "search fixture.test\n"
        "nameserver 127.0.0.53\n"
        "nameserver ::1\n"
        "nameserver 192.0.2.2\n"
        "nameserver 2001:db8::2\n"
        "nameserver 192.0.2.3\n"
        "options timeout:1 attempts:2\n"
    )
    assert text == (
        "search fixture.test\n"
        "nameserver 169.254.1.53\n"
        "nameserver fd00::53\n"
        "nameserver 192.0.2.2\n"
        "nameserver 2001:db8::2\n"
        "nameserver 192.0.2.3\n"
        "options timeout:1 attempts:2\n"
    ), text
    assert args == [
        "--dns-forward", "169.254.1.53", "--dns-host", "127.0.0.53",
        "--dns-forward", "fd00::53", "--dns-host", "::1",
    ], args


def inside():
    print("network fixture: DNS", file=sys.stderr, flush=True)
    assert socket.gethostbyname("fixture.test") == "192.0.2.2"
    answer = subprocess.check_output([
        "dig", "-b", "0.0.0.0#18082", "@192.0.2.2", "fixture.test",
        "+short", "+tries=1", "+time=2",
    ], text=True)
    assert answer.strip() == "192.0.2.2", answer
    print("network fixture: outbound HTTP", file=sys.stderr, flush=True)
    assert urlopen("http://fixture.test:18080/answer", timeout=5).read() == b"peer"
    try:
        socket.create_connection(("127.0.0.1", 18080), timeout=1)
    except OSError:
        pass
    else:
        raise AssertionError("host loopback is reachable")
    # Both namespaces can bind the host's occupied port. No inbound port is
    # forwarded, including ports opened after pasta starts.
    listeners = []
    for port in (18080, 18081):
        listener = socket.socket()
        listener.bind(("0.0.0.0", port))
        listener.listen()
        listeners.append(listener)
    connection = http.client.HTTPConnection("localhost")
    connection.sock = socket.socket(socket.AF_UNIX)
    connection.sock.connect(os.environ["XDG_RUNTIME_DIR"] + "/activity.sock")
    connection.request("POST", "/activity", b'{"event":"working"}')
    assert connection.getresponse().status == 204
    connection.close()
    connection = http.client.HTTPConnection("localhost")
    connection.sock = socket.socket(socket.AF_UNIX)
    connection.sock.connect(os.environ["DOCKER_HOST"].removeprefix("unix://"))
    connection.request("GET", "/info")
    assert "name=rootless" in json.loads(connection.getresponse().read())["SecurityOptions"]
    connection.close()
    if "hang" in sys.argv:
        subprocess.Popen([sys.executable, "-c", "import signal; signal.pause()"], start_new_session=True)
    print(os.readlink("/proc/self/ns/net"), flush=True)
    if "hang" in sys.argv:
        signal.pause()
    assert sys.stdin.readline() == "finish\n"
    raise SystemExit(23)


class Activity(BaseHTTPRequestHandler):
    events = []

    def do_POST(self):
        self.events.append(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


class Docker(BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{"SecurityOptions":["name=rootless"]}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def descendants(pid):
    result = set()
    try:
        children = Path(f"/proc/{pid}/task/{pid}/children").read_text().split()
    except FileNotFoundError:
        return result
    for child in map(int, children):
        result.add(child)
        result.update(descendants(child))
    return result


def check_gc(sandbox):
    host = ["nix-store", "--store", "local"]

    def add(name):
        source = Path("/tmp") / name
        source.mkdir()
        (source / "value").write_text(name)
        return Path(subprocess.check_output([*host, "--add", source], text=True).strip())

    def protected(path):
        result = subprocess.run([*host, "--delete", path], capture_output=True, text=True)
        assert result.returncode and "still alive" in result.stderr, result.stderr

    profile = Path("/nix/var/nix/profiles/default")
    profile.parent.mkdir(exist_ok=True)
    old = add("profile")
    profile.symlink_to(old)
    script = """
        echo ready
        read -r line
        test "$(cat /nix/var/nix/profiles/default/value)" = profile
        nix store info --json >/dev/null
        echo snapshot
        read -r input
        cat "$input/value"
    """
    with subprocess.Popen([*sandbox, "--", "sh", "-ec", script],
                          text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as session:
        assert session.stdout.readline() == "ready\n"
        profile.unlink()
        protected(old)
        later = add("later")
        # Pause Nix after it scans /proc and before it deletes paths.
        gate = "/tmp/gc-ready"
        os.mkfifo(gate)
        with subprocess.Popen([*host, "--delete", later],
                              env=dict(os.environ, _NIX_TEST_GC_SYNC_2=gate)) as gc:
            with open(gate, "w"):
                session.stdin.write("resume\n")
                session.stdin.flush()
                assert session.stdout.readline() == "snapshot\n"
            assert gc.wait() != 0 and later.exists()
        protected(later)
        subprocess.run([*host, "--delete", add("newer")], check=True)
        assert session.communicate(f"{later}\n")[0] == "later" and session.returncode == 0
    subprocess.run([*host, "--delete", old, later], check=True)
    assert not old.exists() and not later.exists()


def check_host_sync(sandbox):
    host = ["nix-store", "--store", "local"]
    shell = shutil.which("sh")
    coreutils = str(Path(shutil.which("mkdir")).parents[1])
    dir_expr = f"""derivation {{
        name = "post-snapshot-dir";
        system = builtins.currentSystem;
        builder = "{shell}";
        args = [ "-ec" "{coreutils}/bin/mkdir -p $out/sub; echo host-dir > $out/sub/data" ];
    }}"""
    wrapper_expr = f"""derivation {{
        name = "post-snapshot-wrapper";
        system = builtins.currentSystem;
        builder = "{shell}";
        dep = {dir_expr};
        args = [ "-ec" "{coreutils}/bin/mkdir -p $out; echo $dep > $out/ref" ];
    }}"""
    host_build = [
        "nix", "--extra-experimental-features", "nix-command", "build",
        "--store", "local", "--option", "sandbox", "false",
        "--offline", "--impure", "--no-link", "--print-out-paths", "--expr",
    ]
    script = """
        nix store info --json >/dev/null
        echo snapshot
        read -r dir_path wrapper_path
        nix path-info --offline "$dir_path" >/dev/null
        refs=$(nix-store --query --references "$wrapper_path")
        case "$refs" in *"$dir_path"*) ;; *) echo "missing ref: $refs" >&2; exit 1 ;; esac
        built=$(nix build --offline --impure --no-link --print-out-paths --builders "" -j0 --expr "$1")
        test "$built" = "$dir_path"
        test "$(cat "$dir_path/sub/data")" = host-dir
        echo synced
        read -r _
    """
    with subprocess.Popen([*sandbox, "--", "sh", "-ec", script, "sync-test", dir_expr],
                          text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as session:
        assert session.stdout.readline() == "snapshot\n"
        # Add and delete a transient path to verify missing intermediate IDs do not block sync.
        transient = Path("/tmp/post-snapshot-transient")
        transient.write_text("transient")
        gone = subprocess.check_output([*host, "--add", transient], text=True).strip()
        subprocess.run([*host, "--delete", gone], check=True)
        # Build a directory and a dependent path on the host after the initial snapshot.
        dir_path = subprocess.check_output([*host_build, dir_expr], text=True).strip()
        wrapper_path = subprocess.check_output([*host_build, wrapper_expr], text=True).strip()
        session.stdin.write(f"{dir_path} {wrapper_path}\n")
        session.stdin.flush()
        assert session.stdout.readline() == "synced\n"
        # Synced host paths must be pinned while the sandbox session is open.
        blocked = subprocess.run([*host, "--delete", wrapper_path], capture_output=True, text=True)
        assert blocked.returncode and "still alive" in blocked.stderr, blocked.stderr
        session.communicate("done\n")
        assert session.returncode == 0
    subprocess.run([*host, "--delete", wrapper_path, dir_path], check=True)
    assert not Path(wrapper_path).exists() and not Path(dir_path).exists()


def check_build_gc(wrapper):
    home = Path("/home/pressure")
    cache = home / ".cache/nix/agent-sandbox"

    def add(name):
        source = home / name
        source.write_text(name)
        return Path(subprocess.check_output(
            ["nix-store", "--store", cache, "--add", source], text=True
        ).strip())

    dead = add("unused")
    live = add("needed")
    (cache / "nix/var/nix/gcroots/needed").symlink_to(live)
    command = [wrapper, "--workspace", home / "check", "--"]
    env = dict(os.environ, HOME=str(home))
    subprocess.run([*command, "true"], env=env, check=True)
    assert (cache / dead.relative_to("/")).exists()
    expr = """derivation {
        name = "pressure-build";
        system = builtins.currentSystem;
        builder = "/bin/sh";
        input = builtins.toFile "pressure-input" "active";
        args = [ "-ec" "
            : > $out
            while test ! -s $out; do
                test $SECONDS -lt 25
                ${builtins.storePath @coreutils@}/bin/sleep 0.1
            done
            echo $(<$input) > $out
        " ];
    }""".replace("@coreutils@", str(Path(shutil.which("sleep")).parents[1]))
    with subprocess.Popen([*command, "nix", "build", "-L", "--no-link", "--offline", "--impure",
                           "--expr", expr], env=env) as build:
        store = cache / "nix/store"
        wait_for(lambda: build.poll() is not None or any(store.rglob("*-pressure-build")))
        assert build.poll() is None
        output = next(store.rglob("*-pressure-build"))
        assert not (cache / dead.relative_to("/")).exists()
        # Trigger another check while the builder still needs its input.
        garbage = add("later-garbage")
        with (cache / "pressure").open("wb") as pressure:
            os.posix_fallocate(pressure.fileno(), 0, 20 * 1024**2)
        wait_for(lambda: build.poll() is not None or not (cache / garbage.relative_to("/")).exists())
        assert build.poll() is None
        assert next(store.glob("*-pressure-input")).read_text() == "active"
        assert (cache / live.relative_to("/")).read_text() == "needed"
        output.write_text("resume")
        assert build.wait() == 0
        assert next(store.glob("*-pressure-build")).read_text().strip() == "active"


def store(wrapper):
    with socket.socket(socket.AF_UNIX) as daemon:
        daemon.bind("/nix/var/nix/daemon-socket/socket")
        checkout = Path("/home/tester/check")
        sandbox = [wrapper, "--workspace"]
        assert Path("/nix/var/nix/daemon-socket/socket").is_socket()
        def local(*args, workspace=checkout):
            return subprocess.check_output([*sandbox, workspace, "--", *args],
                                           text=True).strip()
        assert local("sh", "-ec", 'test ! -e /nix/var/nix/daemon-socket/socket; echo "$NIX_REMOTE"') == "unix:///run/agent-nix.sock"
        assert not Path("/home/tester/.cache/nix/agent-sandbox").exists()
        registry = Path(f"/tmp/agent-sandbox-reservations-{os.getuid()}")
        stale = registry / "store-scratch-stale"
        stale.mkdir()
        (stale / "output").touch()
        stale.chmod(0o500)
        check_gc([*sandbox, checkout])
        check_host_sync([*sandbox, checkout])
        wait_for(lambda: not list(registry.glob("store-scratch-*")))
        check_build_gc(wrapper)
        assert json.loads(local("nix", "store", "info", "--json"))["trusted"] is False
        existing = str(Path(sys.executable).resolve().parents[1])
        assert local("nix", "path-info", "--offline", existing) == existing
        expr = """derivation { name = "agent-local"; system = builtins.currentSystem;
                  requiredSystemFeatures = [ "nixos-test" "big-parallel" ];
                  builder = "/bin/sh"; args = [ "-ec" "
                    test ! -e /home/tester/check
                    test ! -e /run/agent-nix.sock
                    test ! -e /etc/nix/nix.conf
                    test ! -e /build-store
                    test ! -e /dev/kvm
                    echo private-$RANDOM$RANDOM$RANDOM > $out
                  " ]; }"""
        (checkout / "flake.nix").write_text(
            '{ outputs = { self }: { packages.${builtins.currentSystem}.default = ' + expr + '; }; }'
        )
        for args in (["init", "-q"], ["add", "flake.nix"],
                     ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture"]):
            subprocess.run(["git", *args], cwd=checkout, check=True)
        # A new random value distinguishes a rebuild from reuse of the same store path.
        build = ["sh", "-ec", 'out=$(nix build --offline --impure --no-link --print-out-paths "$@"); cat "$out"', "test"]
        # The fixture mounts /dev/null at /dev/kvm. Check scheduling and device access.
        kvm = """derivation { name = "agent-kvm"; system = builtins.currentSystem;
                 requiredSystemFeatures = [ "kvm" ];
                 builder = "/bin/sh"; args = [ "-ec" "
                   test -c /dev/kvm
                   echo kvm > /dev/kvm
                   echo ready > $out
                 " ]; }"""
        assert subprocess.check_output([*sandbox, checkout, "--kvm", "--", *build, "--expr", kvm],
                                       text=True).strip() == "ready"
        with subprocess.Popen([*sandbox, checkout, "--", *build, "."],
                              text=True, stdout=subprocess.PIPE) as peer:
            output, value = local("sh", "-ec", 'out=$(nix build --offline --impure --print-out-paths .); '
                                  'test ! -e /build-store; '
                                  'if touch /nix/store/agent-marker; then exit 1; fi; '
                                  'mkdir new; if mkdir new/.git; then exit 1; fi; echo "$out"; cat result').splitlines()
            assert value.startswith("private-")
            assert peer.communicate()[0].strip() == value and peer.returncode == 0
        assert (checkout / "result").readlink() == Path(output)
        (checkout / "result").unlink()
        assert output.startswith("/nix/store/") and not Path(output).exists()
        local("test", "!", "-e", output)
        assert local("sh", "-ec", 'nix-store --realise "$1" >/dev/null; cat "$1"', "test", output) == value
        assert local(*build, ".") == value
        other = Path("/home/tester/other")
        other.mkdir()
        # A second workspace can reuse the output without a builder or network.
        assert local("sh", "-ec", 'nix build --option substitute true --builders "" -j0 --no-link --impure --expr "$2"; '
                     'cat "$1"', "test", output, expr, workspace=other) == value
        assert subprocess.check_output([*sandbox, other, "--rw", checkout, "--", *build, "--expr", expr],
                                        text=True).strip() == value
        cache = Path("/home/tester/.cache/nix/agent-sandbox")
        assert (cache / output.lstrip("/")).read_text().strip() == value
        for grant in ("--ro", "--rw"):
            refused = subprocess.run([*sandbox, checkout, grant, str(cache), "--", "true"],
                                      text=True, capture_output=True)
            assert refused.returncode and "cannot grant the agent Nix store" in refused.stderr
    print("passed: on-demand untrusted Nix daemon, garbage collection, concurrent builds and offline reuse")


def main():
    wrapper, network, wget, codex_sandbox = sys.argv[1:]
    check_resolver(network)
    def command(*args):
        subprocess.run(args, check=True)

    # The peer is a separate network. No public endpoint or real credential
    # is used. The host DNS stub must work from inside the sandbox too.
    for args in (
        ("netns", "add", "peer"),
        ("link", "add", "uplink", "type", "veth", "peer", "name", "peer0"),
        ("link", "set", "peer0", "netns", "peer"),
        ("address", "add", "192.0.2.1/24", "dev", "uplink"),
        ("link", "set", "uplink", "up"),
        ("-n", "peer", "address", "add", "192.0.2.2/24", "dev", "peer0"),
        ("-n", "peer", "address", "add", "192.0.2.3/24", "dev", "peer0"),
        ("-n", "peer", "address", "add", "10.1.2.3/32", "dev", "peer0"),
        ("-n", "peer", "address", "add", "10.1.2.4/32", "dev", "peer0"),
        ("-n", "peer", "link", "set", "peer0", "up"),
        ("-n", "peer", "link", "set", "lo", "up"),
        ("route", "replace", "default", "via", "192.0.2.2", "dev", "uplink"),
    ):
        command("ip", *args)
    Path("/etc/resolv.conf").write_text("nameserver 127.0.0.53\noptions timeout:1 attempts:2\n")
    fixture = Path("/srv/fixture")
    fixture.mkdir()
    (fixture / "answer").write_text("peer")
    processes = [
        subprocess.Popen(["ip", "netns", "exec", "peer", sys.executable, "-m", "http.server",
                          "18080", "--directory", str(fixture)]),
        subprocess.Popen(["ip", "netns", "exec", "peer", sys.executable, "-m", "http.server",
                          "443", "--directory", str(fixture)]),
        subprocess.Popen(["dnsmasq", "--no-daemon", "--no-resolv", "--bind-interfaces",
                          "--listen-address=127.0.0.53", "--address=/internal.test/10.1.2.3",
                          "--address=/custom.test/192.0.2.3",
                          "--address=/fixture.test/192.0.2.2", "--address=/api.openai.com/192.0.2.2"]),
        subprocess.Popen(["ip", "netns", "exec", "peer", "dnsmasq", "--no-daemon",
                          "--no-resolv", "--bind-interfaces", "--listen-address=192.0.2.2",
                          "--address=/fixture.test/192.0.2.2", "--address=/api.openai.com/192.0.2.2",
                          "--local=/chatgpt.com/", "--address=/chatgpt.com/192.0.2.2"]),
    ]
    # Force pasta to select a different source port on the host.
    occupied = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    occupied.bind(("0.0.0.0", 18082))
    host = ThreadingHTTPServer(("0.0.0.0", 18080), BaseHTTPRequestHandler)
    Thread(target=host.serve_forever, daemon=True).start()
    runtime = Path("/run/user/1000")
    runtime.mkdir(parents=True, exist_ok=True)
    os.chown(runtime, 1000, 100)
    activity = UnixStreamServer(str(runtime / "activity.sock"), Activity)
    os.chown(runtime / "activity.sock", 1000, 100)
    Thread(target=activity.serve_forever, daemon=True).start()
    env = dict(HOME="/home/tester", PATH=os.environ["PATH"], XDG_RUNTIME_DIR=str(runtime))

    def user():
        os.setgroups([])
        os.setgid(100)
        os.setuid(1000)

    def launch(work, *args):
        process = subprocess.Popen([wrapper, "--docker", "--profile", "hooks", "--workspace", str(work),
                                    "--", sys.executable, __file__, "inside", *args],
                                   env=env, preexec_fn=user, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        processes.append(process)
        return process

    try:
        processes.append(subprocess.Popen([sys.executable, __file__, "docker"], env=env, preexec_fn=user))
        wait_for(lambda: (runtime / "docker.sock").exists())
        def peer_ready():
            try:
                return (socket.gethostbyname("fixture.test") == "192.0.2.2"
                        and urlopen("http://192.0.2.2:18080/answer", timeout=1).read() == b"peer"
                        and urlopen("http://192.0.2.2:443/answer", timeout=1).read() == b"peer")
            except OSError:
                return False
        wait_for(peer_ready)
        Path("/home/tester/check").mkdir()
        os.chown("/home/tester/check", 1000, 100)
        for address in ("192.0.2.3", "10.1.2.3", "10.1.2.4"):
            assert urlopen(f"http://{address}:443/answer", timeout=2).read() == b"peer"
        assert urlopen("http://10.1.2.3:18080/answer", timeout=2).read() == b"peer"
        # A Git input is fetched by the client. A fixed-output build uses the daemon.
        command("git", "init", "-q", str(fixture))
        command("git", "-C", str(fixture), "add", "answer")
        command("git", "-C", str(fixture), "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                "commit", "-qm", "fixture")
        command("git", "-C", str(fixture), "update-server-info")
        git = 'builtins.readFile ((builtins.fetchGit "http://10.1.2.3:443/.git") + "/answer")'
        assert subprocess.check_output(["nix-instantiate", "--eval", "--expr", git],
                                       env=env, preexec_fn=user, text=True).strip() == '"peer"'

        def fetch(name, address, allowed, port=443):
            expr = f"""derivation {{ name = "{name}"; system = builtins.currentSystem;
              builder = "builtin:fetchurl"; url = "http://{address}:{port}/answer";
              outputHash = builtins.hashString "sha256" "peer"; outputHashAlgo = "sha256";
            }}"""
            result = subprocess.run(["nix-build", "--no-out-link", "-E", expr], env=env,
                                    preexec_fn=user, capture_output=True, text=True)
            if allowed:
                assert result.returncode == 0, result.stderr
                assert Path(result.stdout.strip()).read_text() == "peer"
            else:
                assert result.returncode and "Failed to connect" in result.stderr, result.stderr

        fetch("public", "fixture.test", True)
        fetch("private", "10.1.2.3", False)
        command("systemctl", "restart", "nix-daemon.service")
        fetch("private-restart", "10.1.2.3", False)
        fetch("loopback", "127.0.0.1", False, 18080)
        fetch("local", "192.0.2.1", False, 18080)
        fetch("public-restart", "fixture.test", True)

        # Exercise network connections with the nested repository filters active.
        Path("/home/tester/check/nested/.git").mkdir(parents=True)
        for sandbox, mode, profile, hosts, grant in [
            (wrapper, "private", "offline", [], []),
            (wrapper, "private", "codex", ["api.openai.com"], []),
            (wrapper, "internet", "offline", ["api.openai.com"], []),
            (codex_sandbox, "private", "codex", ["custom.test"], ["internal.test"]),
            (wrapper, "internet", "offline", [], ["internal.test"]),
        ]:
            extra = ["--allow-host", *grant] if grant else []
            subprocess.run([sandbox, "--network", mode, "--profile", profile, *extra, "--workspace",
                            "/home/tester/check", "--", sys.executable, "-S", "-c", """
import socket, sys
mode, *hosts = sys.argv[1:]
endpoints = set()
for host in hosts:
    from urllib.request import urlopen
    endpoints.add((socket.gethostbyname(host), 443))
    assert urlopen(f"http://{host}:443/answer", timeout=3).read() == b"peer"
assert int(open('/proc/self/status').read().split('CapEff:')[1].split()[0], 16) == 0
if not hosts:
    import json, os, subprocess
    os.makedirs("new/sub")
    os.rename("new/sub", "moved")
    assert os.path.isdir("moved")
    with open("new/file", "w") as stream:
        stream.write("data")
    os.rename("new/file", "moved/file")
    os.link("moved/file", "new/link")
    assert os.path.samefile("moved/file", "new/link")
    assert open("/etc/resolv.conf").read() == "options timeout:0 attempts:1\\n"
    info = subprocess.check_output(["nix", "store", "info", "--json"])
    assert json.loads(info)["trusted"] is False
for addr in [('10.1.2.3', 443), ('10.1.2.4', 443), ('10.1.2.3', 18080),
             ('192.0.2.3', 443), ('192.0.2.2', 443), ('192.0.2.2', 18080)]:
    with socket.socket() as sock:
        sock.settimeout(2)
        allowed = addr in endpoints or (mode == 'internet' and addr[0].startswith('192.0.2.'))
        assert (sock.connect_ex(addr) == 0) == allowed, addr
""", mode, *hosts, *grant],
                           env=env, preexec_fn=user, check=True)
        for number, stop in enumerate((None, signal.SIGTERM, signal.SIGKILL)):
            if number == 1:
                # The first server has no listener. The peer is the backup.
                Path("/etc/resolv.conf").write_text(
                    "nameserver 127.0.0.54\nnameserver 192.0.2.2\n"
                    "options timeout:1 attempts:2\n"
                )
                wait_for(peer_ready)
            work = Path(f"/home/tester/work-{number}")
            work.mkdir()
            os.chown(work, 1000, 100)
            process = launch(work, *(["hang"] if stop else []))
            namespace = process.stdout.readline().strip()
            assert namespace.startswith("net:[") and namespace != os.readlink("/proc/self/ns/net"), namespace
            try:
                socket.create_connection(("127.0.0.1", 18081), timeout=1)
            except OSError:
                pass
            else:
                raise AssertionError("sandbox port was forwarded")
            pids = descendants(process.pid)
            assert pids
            if stop:
                process.send_signal(stop)
            stdout, _ = process.communicate(None if stop else "finish\n")
            if not stop:
                assert process.returncode == 23, (process.returncode, stdout)
            wait_for(lambda: all(not Path(f"/proc/{pid}").exists() for pid in pids))
            assert not list(Path("/tmp").glob("agent-sandbox-network-*"))
        assert len(Activity.events) == 3, Activity.events
        # The standalone Codex client uses musl. The DNS server is on the peer.
        Path("/etc/resolv.conf").write_text("nameserver 192.0.2.2\noptions timeout:1 attempts:1\n")
        subprocess.run([wrapper, "--network", "host", "--profile", "hooks", "--profile", "codex",
                        "--workspace", str(work), "--", sys.executable, "-c", """
import socket, subprocess, sys
socket.create_connection(("127.0.0.1", 18080), timeout=1).close()
with socket.socket(type=socket.SOCK_DGRAM) as sock:
    sock.bind(("0.0.0.0", 0))
    assert sock.getsockname()[0] == "127.0.0.1"
assert subprocess.check_output([sys.argv[1], "-qO-", "http://chatgpt.com:443/answer"]) == b"peer"
""", wget], env=env, preexec_fn=user, check=True)
        print("passed: DNS fallback, outbound access, port isolation, Unix activity socket, rootless Docker, exit status and cleanup")
    finally:
        for process in reversed(processes):
            if process.poll() is None:
                process.kill()
            process.wait()
        occupied.close()
        host.shutdown()
        activity.shutdown()


if __name__ == "__main__":
    if sys.argv[1:2] == ["store"]:
        faulthandler.dump_traceback_later(300, exit=True)
        store(sys.argv[2])
    elif sys.argv[1:2] == ["inside"]:
        inside()
    elif sys.argv[1:2] == ["docker"]:
        with UnixStreamServer(os.environ["XDG_RUNTIME_DIR"] + "/docker.sock", Docker) as server:
            server.serve_forever()
    else:
        main()
