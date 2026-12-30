import os
import sys
import time

from yolo_session import check_login, resume


def needs_check(auth):
    oauth = auth.get("claudeAiOauth") or {}
    return oauth.get("refreshToken") and (oauth.get("expiresAt") or 0) <= (time.time() + 300) * 1000


script, online, refresh, mode, *args = sys.argv[1:]
if mode == "sandbox":
    if args[:1] not in (["auth"], ["--version"], ["-v"], ["--help"], ["-h"]):
        os.environ["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        check_login(
            ".claude/.login/.credentials.json",
            needs_check,
            ["claude", "-p", "/model", "--strict-mcp-config", "--settings", '{"disableAllHooks":true}'],
        )
    resume()
os.execv(script, [script, online, refresh, mode, *args])
