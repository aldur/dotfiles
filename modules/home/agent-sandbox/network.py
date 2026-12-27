"""Supervise pasta and provide DNS inside its network namespace."""

import argparse
from contextlib import ExitStack
import ctypes
import ipaddress
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time


PR_SET_PDEATHSIG = 1
PR_SET_CHILD_SUBREAPER = 36
PR_CAP_AMBIENT = 47
PR_CAP_AMBIENT_CLEAR_ALL = 4


def resolver(text):
    addresses = {4: "169.254.1.53", 6: "fd00::53"}
    seen, lines, args = set(), [], []
    for line in text.splitlines():
        fields = line.split()
        if fields[:1] != ["nameserver"]:
            lines.append(line)
            continue
        if len(fields) < 2:
            continue
        version = ipaddress.ip_address(fields[1]).version
        if version not in seen:
            seen.add(version)
            address = addresses[version]
            lines.append(f"nameserver {address}")
            args += ["--dns-forward", address, "--dns-host", fields[1]]
        else:
            lines.append(line)
    return "\n".join(lines) + "\n", args


# Resolve once so the client and the firewall use the same addresses.
def endpoints(names, *, explicit=False):
    hosts = []
    addresses = {4: set(), 6: set()}

    def resolve(name):
        try:
            return socket.getaddrinfo(name, 443, type=socket.SOCK_STREAM)
        except socket.gaierror:
            if explicit:
                raise SystemExit("agent-sandbox: cannot resolve --allow-host")
            print(f"agent-sandbox: cannot resolve {name}", file=sys.stderr)
            return []

    names = list(dict.fromkeys(names))
    if len(names) > 1:
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = pool.map(resolve, names)
    else:
        results = map(resolve, names)
    for name, records in zip(names, results, strict=True):
        for *_, address in records:
            ip = ipaddress.ip_address(address[0])
            if explicit and (ip.is_loopback or ip.is_link_local or ip.is_multicast
                             or ip.is_unspecified or ip.is_reserved or address[0].startswith("0.")):
                raise SystemExit("agent-sandbox: invalid --allow-host address")
            addresses[ip.version].add(str(ip))
            hosts.append(f"{ip} {name}\n")
    return addresses, "".join(dict.fromkeys(hosts))


def allow_https(addresses):
    for version, family in ((4, "ip"), (6, "ip6")):
        if addresses[version]:
            ips = ", ".join(sorted(addresses[version]))
            yield f"{family} daddr {{ {ips} }} tcp dport 443 accept"


def firewall(addresses, extra):
    rules = [
        'oifname "lo" accept',
        'icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept',
    ]
    if addresses is None:
        for family, address in (("ip", "169.254.1.53"), ("ip6", "fd00::53")):
            rules.append(f"{family} daddr {address} meta l4proto {{ udp, tcp }} th dport 53 accept")
    rules.extend(allow_https(extra))
    rules.append('include "@rejectPrivate@"')
    if addresses is None:
        rules.append("accept")
    else:
        rules.extend(allow_https(addresses))
        rules.append("reject")
    return ("table inet agent {\nchain output {\ntype filter hook output priority filter; policy drop;\n"
            + "\n".join(rules) + "\n}\n}\n")


def children():
    """The children of this process, also adopted ones: it is a subreaper.

    /proc/PID/task/TID/children needs CONFIG_PROC_CHILDREN, which some kernels
    (for example ChromeOS) do not have. Read the parent of each process.
    """
    found = []
    for entry in os.scandir("/proc"):
        if not entry.name.isdigit():
            continue
        try:
            stat = Path(entry.path, "stat").read_text()
        except OSError:
            continue
        # The command name can contain spaces and ")": the state and the
        # parent come after its last ")".
        if int(stat[stat.rindex(")") + 2:].split()[1]) == os.getpid():
            found.append(int(entry.name))
    return found


def cleanup():
    # Reap descendants too, including helpers left by a failed setup.
    deadline = time.monotonic() + 3
    while pending := children():
        signum = signal.SIGTERM if time.monotonic() < deadline else signal.SIGKILL
        for pid in pending:
            try:
                os.kill(pid, signum)
            except ProcessLookupError:
                pass
        try:
            while os.waitpid(-1, os.WNOHANG)[0]:
                pass
        except ChildProcessError:
            return
        time.sleep(0.02)


def main():
    parent = os.getppid()
    parser = argparse.ArgumentParser()
    parser.add_argument("--nft", required=True)
    parser.add_argument("--allow-host", action="append", default=[])
    parser.add_argument("--extra-host", action="append", default=[])
    parser.add_argument("--internet", action="store_true")
    parser.add_argument("--pasta")
    parser.add_argument("--bwrap")
    parser.add_argument("--wait-dir", type=Path)
    parser.add_argument("--seccomp", required=True)
    options, command = parser.parse_known_args()
    command = command[1:]

    def interrupted(signum, _frame):
        raise SystemExit(128 + signum)

    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    libc = ctypes.CDLL(None, use_errno=True)
    for option, value in ((PR_SET_PDEATHSIG, signal.SIGTERM), (PR_SET_CHILD_SUBREAPER, 1)):
        if libc.prctl(option, value, 0, 0, 0):
            raise OSError(ctypes.get_errno(), "cannot supervise private network")
    if os.getppid() != parent:
        return 143

    if options.wait_dir is not None:
        # This is still the trusted launcher, before the filesystem sandbox.
        # Keep the host PID namespace so shared reservation records stay valid.
        ready = options.wait_dir / "ready.new"
        ready.write_text(str(os.getpid()))
        ready.replace(options.wait_dir / "ready")
        deadline = time.monotonic() + 15
        while not (options.wait_dir / "go").exists():
            if time.monotonic() >= deadline:
                raise RuntimeError("private network setup timed out")
            time.sleep(0.02)
        subprocess.run([options.nft, "-f", options.wait_dir / "rules"], check=True)
        # Clear ambient CAP_NET_ADMIN before exec of the ordinary launcher.
        if libc.prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0):
            raise OSError(ctypes.get_errno(), "cannot clear ambient capabilities")
        fd = os.open(options.seccomp, os.O_RDONLY)
        os.dup2(fd, 3, inheritable=True)
        os.set_inheritable(3, True)
        if fd != 3:
            os.close(fd)
        os.execv(command[0], command)

    if not options.pasta or not options.bwrap:
        parser.error("--pasta and --bwrap are required")

    with tempfile.TemporaryDirectory(prefix="agent-sandbox-network-") as directory:
        directory = Path(directory)
        path = directory / "resolv.conf"
        host = Path("/etc/resolv.conf")
        addresses = None
        extra, pinned = endpoints(options.extra_host, explicit=True)
        if options.internet:
            hosts = Path("/etc/hosts")
            entries = hosts.read_text() if pinned and hosts.exists() else ""
            text, dns = resolver(host.read_text() if host.exists() else "")
        else:
            addresses, entries = endpoints(name for name in options.allow_host if name not in options.extra_host)
            entries = "127.0.0.1 localhost\n::1 localhost\n" + entries
            text, dns = "", []
        if entries or pinned:
            hosts = directory / "hosts"
            hosts.write_text(pinned + entries)
            index = command.index("--")
            command[index:index] = ["--hosts", str(hosts)]
        (directory / "rules").write_text(firewall(addresses, extra))
        path.write_text(text)
        index = command.index("--")
        command[index:index] = ["--resolv-conf", str(path)]
        try:
            # The first bubblewrap only creates the network namespace. The
            # trusted launcher then builds the normal empty-root sandbox.
            # --dev-bind: --bind adds nodev, and the inner sandbox mounts its
            # /dev/null and the other devices from this tree.
            process = subprocess.Popen([
                options.bwrap, "--die-with-parent", "--unshare-user", "--unshare-net",
                "--cap-add", "CAP_NET_ADMIN", "--dev-bind", "/", "/", "--", sys.executable, "-I", __file__,
                "--wait-dir", str(directory), "--nft", options.nft, "--seccomp", options.seccomp, "--", *command,
            ])

            def wait_file(path, children):
                deadline = time.monotonic() + 15
                while not path.exists():
                    if any(child.poll() is not None for child in children):
                        raise RuntimeError("private network setup failed")
                    if time.monotonic() >= deadline:
                        raise RuntimeError("private network setup timed out")
                    time.sleep(0.02)

            wait_file(directory / "ready", [process])
            pid = int((directory / "ready").read_text())
            pasta = subprocess.Popen([
                options.pasta, "--foreground", "--config-net", "--quiet", "--no-map-gw",
                "-t", "none", "-u", "none", "-T", "none", "-U", "none", *dns,
                "--pid", str(directory / "pasta.pid"),
                "--userns", f"/proc/{pid}/ns/user", "--netns", f"/proc/{pid}/ns/net",
            ])
            wait_file(directory / "pasta.pid", [process, pasta])
            (directory / "go").touch()
            # Sleep until either child exits. An interactive session can last days.
            with ExitStack() as stack:
                poll = select.poll()
                for child in (process, pasta):
                    fd = os.pidfd_open(child.pid)
                    stack.callback(os.close, fd)
                    poll.register(fd, select.POLLIN)
                poll.poll()
            if process.poll() is None:
                # pasta can exit before bubblewrap reports the launcher's status.
                if pasta.poll() != 0:
                    raise RuntimeError("private network helper stopped")
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    pass
                else:
                    raise RuntimeError("private network helper stopped")
            result = process.wait()
            return result if result >= 0 else 128 - result
        finally:
            for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
                signal.signal(signum, signal.SIG_IGN)
            cleanup()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError) as error:
        print(f"agent-sandbox: {error}", file=sys.stderr)
        sys.exit(1)
