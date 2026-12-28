"""Check private procfs using an outer process with the same Unix UID."""
import errno
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def probe(outer_namespace, outer_pid, secret):
    status = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines())
    assert status["NoNewPrivs"].strip() == "1"
    assert status["Seccomp"].strip() == "2"
    assert all(int(status[name], 16) == 0 for name in ("CapEff", "CapPrm", "CapInh", "CapAmb"))
    # Syd keeps only CAP_SYS_PTRACE in the bounding set.
    assert int(status["CapBnd"], 16) & ~(1 << 19) == 0
    assert os.readlink("/proc/self/ns/pid") != outer_namespace
    assert int(os.readlink("/proc/self")) == os.getpid()
    assert status["NSpid"].split() == [str(os.getpid())]
    try:
        os.kill(int(outer_pid), 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError("outer PID reachable through the private PID namespace")
    # Check every visible process, including bubblewrap's setup/supervisor
    # processes, for a root that could bypass the filesystem allowlist.
    for process in Path("/proc").iterdir():
        if not process.name.isdecimal():
            continue
        try:
            (process / "root" / secret.lstrip("/")).read_bytes()
        except OSError as error:
            assert error.errno in (errno.ENOENT, errno.EACCES, errno.EPERM, errno.ESRCH), (process, error)
        else:
            raise AssertionError(f"outer file reachable through {process}/root")
    # Neither procfs nor the Git metadata can be written through the bind.
    for path in ("/proc/sys/kernel/hostname", ".git/config"):
        try:
            with open(path, "w"):
                pass
        except OSError as error:
            assert error.errno in (errno.EROFS, errno.EACCES, errno.EPERM), (path, error)
        else:
            raise AssertionError(f"protected path writable: {path}")
    # Only Syd protects a new repository in a writable directory.
    Path("nested").mkdir()
    try:
        Path("nested/.git").mkdir()
    except PermissionError:
        pass
    else:
        raise AssertionError("Syd allowed a new Git repository")
    Path("result").write_text("sandboxed")


def main():
    if len(sys.argv) > 1:
        probe(*sys.argv[1:])
        return
    assert os.getuid() != 0
    wrapper = next(Path("/nix/store").glob("*-agent-sandbox/bin/agent-sandbox"))
    with tempfile.TemporaryDirectory() as directory:
        base = Path(directory)
        workspace = base / "workspace"
        (workspace / ".git").mkdir(parents=True)
        (workspace / ".git/config").write_text("fixture\n")
        secret = base / "secret"
        secret.write_text("fixture-secret")
        outer = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
        try:
            assert outer.pid > 2
            command = [str(wrapper), "--profile", "pi", "--workspace", str(workspace)]
            script = Path(__file__).resolve()
            if not script.is_relative_to("/nix/store"):
                command += ["--ro", str(script)]
            subprocess.run([
                *command, "--", sys.executable, str(script),
                os.readlink("/proc/self/ns/pid"), str(outer.pid), str(secret),
            ], check=True)
            assert outer.poll() is None
        finally:
            outer.terminate()
            outer.wait(timeout=10)
        assert (workspace / "result").read_text() == "sandboxed"
        assert (workspace / ".git/config").read_text() == "fixture\n"
        assert secret.read_text() == "fixture-secret"
    print("passed: private procfs, private namespaces, outer process access and Git protection")


if __name__ == "__main__":
    main()
