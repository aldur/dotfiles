import json
import os
from pathlib import Path
import subprocess
import sys
import time

import claude_state as state
from login import check_login, resume


CHECK = ["claude", "-p", "/model", "--strict-mcp-config", "--settings", '{"disableAllHooks":true}']
STAMP = ".claude/yolo-refresh"
MAX_AGE = 7 * 24 * 3600
TRAFFIC = "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"
MANAGEMENT = {
    "help", "accept-program", "agents",
    "auth", "auto-mode", "doctor", "gateway", "import", "install", "logs", "mcp",
    "plugin", "plugins", "purge", "respawn", "rm", "setup-token",
    "stop", "kill", "update", "upgrade",
}


def is_management(args):
    options = args[:args.index("--")] if "--" in args else args
    if {"-h", "--help", "-v", "--version"}.intersection(options):
        return True
    if "-p" in options or "--print" in options:
        return False
    words = iter(options)
    for arg in words:
        if arg in ("--model", "--agent", "--settings", "--setting-sources", "--effort", "-r", "--resume"):
            next(words, None)
        elif not arg.startswith("-"):
            return arg in MANAGEMENT
    return False


def needs_check(auth):
    oauth = auth.get("claudeAiOauth") or {}
    return oauth.get("refreshToken") and (oauth.get("expiresAt") or 0) <= (time.time() + 300) * 1000


def fresh(stamp, version, now):
    fields = stamp.split()
    if len(fields) != 2 or fields[0] != version:
        return False
    timestamp = fields[1]
    return len(timestamp) <= 10 and timestamp.isdigit() and 0 <= now - int(timestamp) < MAX_AGE


def refresh_models(home, sandbox, force):
    if sandbox:
        if not force:
            return
    else:
        try:
            output = subprocess.check_output(["claude", "--version"], cwd=home, stderr=subprocess.DEVNULL,
                                             timeout=15).split()
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            return
        if not output:
            return
        version, now = output[0], int(time.time())
        if not force:
            try:
                with state.state_file(home, STAMP) as fd:
                    if fresh(state.read(fd), version, now):
                        return
            except FileNotFoundError:
                pass

    print("claude-yolo: refreshing the model list", file=sys.stderr)
    env = dict(os.environ, DISABLE_AUTOUPDATER="1")
    env.pop(TRAFFIC, None)
    try:
        subprocess.run(CHECK, cwd=home, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=15, check=True)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        print("claude-yolo: model list refresh failed, using the cached list", file=sys.stderr)
        return
    if not sandbox:
        with state.state_file(home, STAMP, write=True, create=True) as fd:
            state.write(fd, version + b" " + str(now).encode() + b"\n")


def trust_workspace(home, profile):
    try:
        with state.state_file(home, profile, write=True) as fd:
            content = state.read(fd)
            if not content:
                return
            settings = json.loads(content)
            try:
                project = settings.setdefault("projects", {}).setdefault(os.getcwd(), {})
                project["hasTrustDialogAccepted"] = True
            except (TypeError, AttributeError) as error:
                raise ValueError(f"invalid project settings in {profile}") from error
            updated = json.dumps(settings, indent=2, ensure_ascii=False) + "\n"
            state.write_if_changed(fd, content, updated.encode())
    except FileNotFoundError:
        pass


def launch(argv):
    flags = set()
    while argv[0].startswith("--"):
        flags.add(argv.pop(0))
    mode, *args = argv
    home = Path.home()
    sandbox = mode == "sandbox"
    management = is_management(args)
    if sandbox:
        if management:
            resume()
        else:
            os.environ[TRAFFIC] = "1"
            check_login(".claude/.login/.credentials.json", needs_check, CHECK)
        os.environ["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
        os.environ["CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS"] = "1"
    else:
        if "--prefer-local" in flags:
            os.environ["PATH"] = f"{home}/.local/bin:{os.environ['PATH']}"
        if "--update" in flags:
            os.chdir(home)
            os.environ.pop("DISABLE_AUTOUPDATER", None)
            os.environ.pop(TRAFFIC, None)
            os.execvp("claude", ["claude", *args])

    online = "--online" in flags
    if online:
        os.environ.pop(TRAFFIC, None)
    else:
        os.environ[TRAFFIC] = "1"
    if not management:
        if not online or "--refresh" in flags:
            refresh_models(home, sandbox, "--refresh" in flags)
        trust_workspace(home, ".claude/.claude.json" if sandbox else ".claude.json")
    os.environ.update(IS_SANDBOX="1", CLAUBBIT="1")
    os.execvp("claude", ["claude", "--dangerously-skip-permissions", *args])


if __name__ == "__main__":
    try:
        launch(sys.argv[1:])
    except (OSError, ValueError) as error:
        print(f"claude-yolo: {error}", file=sys.stderr)
        sys.exit(1)
