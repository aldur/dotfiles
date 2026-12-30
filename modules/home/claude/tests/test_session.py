import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import session


class ClaudeSession(unittest.TestCase):
    def test_stamp(self):
        now = 1_800_000_000
        for age in (0, session.MAX_AGE - 1):
            self.assertTrue(session.fresh(f"v1 {now-age}\n".encode(), b"v1", now))
        self.assertFalse(session.fresh(f"v1 {now}\n".encode(), b"v2", now))
        for value in ("", "bad", "1+2", "+1", "-1", "0x10", "1 2", "9" * 100,
                      "0000000000", "0000000008", f"0{now}", now + 1, now - session.MAX_AGE):
            with self.subTest(value=value):
                self.assertFalse(session.fresh(f"v1 {value}\n".encode(), b"v1", now))

    def test_command_names_as_values(self):
        for args in (["--print", "help"], ["--model", "auth"], ["--model", "x", "--resume", "auth"]):
            self.assertFalse(session.is_management(args))
        self.assertTrue(session.is_management(["--model", "x", "auth", "status"]))

    @patch("time.time", return_value=1000)
    def test_login_threshold(self, _):
        for expiry, expected in ((None, True), (1300000, True), (1300001, False)):
            oauth = {"refreshToken": "token", "expiresAt": expiry}
            self.assertEqual(session.needs_check({"claudeAiOauth": oauth}), expected)
        self.assertFalse(session.needs_check({}))

    def test_trust_preserves_file_and_unrelated_settings(self):
        with tempfile.TemporaryDirectory() as home:
            profile = Path(home) / ".claude.json"
            session.trust_workspace(home, profile.name)
            self.assertFalse(profile.exists())
            profile.write_text('{"local":true}')
            profile.chmod(0o644)
            inode = profile.stat().st_ino
            session.trust_workspace(home, profile.name)
            self.assertEqual(profile.stat().st_ino, inode)
            self.assertEqual(profile.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(profile.read_text()), {
                "local": True, "projects": {os.getcwd(): {"hasTrustDialogAccepted": True}},
            })

    @patch("subprocess.check_output", return_value=b"v2 (Claude Code)")
    @patch("subprocess.run", side_effect=subprocess.TimeoutExpired("claude", 15))
    def test_timeout_preserves_stamp(self, run, _):
        with tempfile.TemporaryDirectory() as home:
            stamp = Path(home) / session.STAMP
            stamp.parent.mkdir(mode=0o700)
            stamp.write_bytes(b"v1 1\n")
            stamp.chmod(0o600)
            session.refresh_models(home, sandbox=False, force=False)
            run.assert_called_once()
            self.assertEqual(stamp.read_bytes(), b"v1 1\n")

    @patch("session.resume")
    @patch("session.check_login")
    @patch("session.refresh_models")
    @patch("os.execvp")
    def test_management_preserves_trust(self, execute, refresh, login, resume):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, HOME=home):
            (Path(home) / ".claude").mkdir()
            for mode in ("host", "sandbox"):
                profile = Path(home) / (".claude.json" if mode == "host" else ".claude/.claude.json")
                profile.write_bytes(b"{}")
                for args in (["--version"], ["auth", "status"], ["mcp", "list"], ["auth", "--help"],
                             ["plugin", "list"], ["doctor"], ["--verbose", "auth", "status"]):
                    with self.subTest(mode=mode, args=args):
                        session.launch([mode, *args])
                        execute.assert_called_with("claude", ["claude", "--dangerously-skip-permissions", *args])
                        self.assertEqual(profile.read_bytes(), b"{}")
                        refresh.assert_not_called()
                        login.assert_not_called()
            resume.assert_called()

    @patch("os.execvp")
    @patch("subprocess.check_output", return_value=b"v2")
    @patch("subprocess.run")
    def test_online_explicit_refresh(self, run, version, execute):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, HOME=home):
            profile = Path(home) / ".claude.json"
            profile.write_bytes(b"{}")
            session.launch(["--online", "--refresh", "host", "--", "auth"])
            run.assert_called_once()
            self.assertEqual(run.call_args.kwargs["cwd"], Path(home))
            self.assertNotIn(session.TRAFFIC, os.environ)
            self.assertTrue(json.loads(profile.read_bytes())["projects"][os.getcwd()]["hasTrustDialogAccepted"])


if __name__ == "__main__":
    unittest.main()
