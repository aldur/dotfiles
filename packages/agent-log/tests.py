"""Regression tests for discovery, search, uncached reads and fzf."""

import hashlib
import json
import os
from pathlib import Path
import contextlib
import errno
import fcntl
import pty
import pyte
import re
import select
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest


BINARY = str(Path(sys.argv.pop(1)).resolve())


class AgentLogTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="agent-log-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.project = self.root / "project ' with spaces"
        self.project.mkdir()
        self.runtime = self.root / "runtime"
        self.runtime.mkdir(mode=0o700)
        self.env = dict(os.environ, HOME=str(self.root), XDG_CACHE_HOME=str(self.root / "cache"),
                        PI_CODING_AGENT_DIR=str(self.root / ".pi/agent"), NO_COLOR="1",
                        XDG_RUNTIME_DIR=str(self.runtime))
        self.env.pop("FZF_INPUT_LABEL", None)
        self.env.pop("FZF_DEFAULT_OPTS", None)
        self.env.pop("FZF_DEFAULT_OPTS_FILE", None)
        renderers = self.root / "renderers"
        renderers.mkdir()
        glow = renderers / "glow"
        glow.write_text(f"#!{sys.executable}\nimport os, sys\n"
                        "log = os.environ.get('GLOW_LOG')\n"
                        "log and open(log, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
                        "sys.stdout.write(sys.stdin.read())\n")
        glow.chmod(0o700)
        self.env["PATH"] = str(renderers) + os.pathsep + self.env["PATH"]
        self.files = []
        for name, hour in [("claude", 10), ("pi", 11), ("codex", 12)]:
            directory = {"claude": ".claude/projects/unusual", "pi": ".pi/agent/sessions/unusual",
                         "codex": ".codex/sessions/2026/08/10"}[name]
            path = self.root / directory / f"{name}.jsonl"
            path.parent.mkdir(parents=True)
            stamp = f"2026-08-10T{hour}:00:00.000Z"
            text = f"First {name} prompt"
            if name == "claude":
                records = [{"type": "user", "cwd": str(self.project), "timestamp": stamp,
                            "message": {"content": text}}]
            elif name == "pi":
                records = [{"type": "session", "id": name, "cwd": str(self.project), "timestamp": stamp},
                           {"type": "message", "timestamp": stamp, "message": {"role": "user", "content": text}}]
            else:
                records = [{"type": "session_meta", "timestamp": stamp, "payload": {"id": name, "cwd": str(self.project)}},
                           {"type": "response_item", "timestamp": stamp, "payload": {"type": "message", "role": "user", "content": text}},
                           {"type": "response_item", "timestamp": stamp, "payload": {"type": "reasoning", "summary": [{"text": "DeepThought Café"}]}},
                           {"type": "response_item", "timestamp": stamp, "payload": {"type": "function_call_output", "output": "ToolOnly needle buried in the middle"}},
                           {"type": "response_item", "timestamp": stamp, "payload": {"type": "message", "role": "assistant", "content": "FinalAnswer"}}]
            path.write_text("\n".join(map(json.dumps, records)) + "\n")
            self.files.append(path)

    def run_log(self, *args, env=None, cwd=None):
        return subprocess.run([BINARY, *map(str, args)], env=env or self.env, cwd=cwd or self.project,
                              text=True, capture_output=True, check=True).stdout

    def ids(self, *args, **kwargs):
        return [line.split("\t")[3] for line in self.run_log("--all", "--list", *args, **kwargs).splitlines() if line]

    def test_summary_matches_full_parser(self):
        extra = [
            {"type": "assistant", "message": {"model": "claude-model"}},
            {"type": "model_change", "provider": "test", "modelId": "pi-model"},
            {"type": "turn_context", "payload": {"model": "codex-model"}},
        ]
        for path, record in zip(self.files, extra):
            path.write_text(path.read_text() + json.dumps(record) + "\n")
        expected = self.run_log("--list", "--show-model")
        for model in ("claude-model", "test/pi-model", "codex-model"):
            self.assertIn(model, expected)
        for path in self.files:
            path.write_text("42\n" + path.read_text())
        self.assertEqual(self.run_log("--list", "--show-model"), expected)

    def test_session_reports(self):
        rows = json.loads(self.run_log("--json"))
        self.assertEqual([r["id"] for r in rows], ["codex", "pi", "claude"])
        for row, path, command in zip(rows, reversed(self.files),
                                      ["codex resume", "pi --session", "claude --resume"]):
            self.assertEqual(row["path"], str(path))
            self.assertEqual(row["cwd"], str(self.project))
            self.assertEqual(shlex.split(row["resume"]),
                             ["cd", "--", str(self.project), "&&", *command.split(), row["id"]])
        self.assertEqual(self.run_log("--resume", "--newest"), rows[0]["resume"] + "\n")
        table = self.run_log("--table", "--since", "2026-08-10 11:00")
        self.assertIn("LAST ACTIVE UTC", table)
        self.assertIn("First pi prompt", table)
        self.assertNotIn("claude", table)
        self.assertIn("codex resume codex", table)
        self.assertEqual(self.run_log("--json", "--query", "missing"), "[]\n")
        self.assertEqual(self.run_log("_accept", "resume").split("+")[0], "print(resume)")
        self.files[1].write_text(self.files[1].read_text().replace('"id": "pi"', '"id": "; false"'))
        self.assertEqual(self.run_log("--resume", "--agent", "pi"), "")

    def test_recent_agy(self):
        root = self.root / ".gemini/antigravity-cli"
        directory = root / "conversations"
        directory.mkdir(parents=True)
        session = "12345678-1234-1234-1234-123456789012"
        task = root / "brain" / session / "task.md"
        task.parent.mkdir(parents=True)
        task.write_text("# Fix upload\n")
        path = directory / (session + ".pb")
        path.write_bytes(b"\\xff")
        old = directory / ("a" + session[1:] + ".pb")
        old.write_bytes(b"\\xff")
        os.utime(old, (1, 1))
        (directory / "other.pb").touch()
        self.assertEqual(self.ids("--since", "-1h"), [session])
        self.assertEqual(self.ids("--agent", "agy", "--query", "upload"), [session])
        self.assertIn(session, self.run_log("--all", "--table"))
        self.assertNotIn(session, self.run_log("--table", "."))
        rows = json.loads(self.run_log("--all", "--agent", "agy", "--json", "--since", "-1h"))
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["last_activity"], int(path.stat().st_mtime))
        self.assertEqual(rows[0]["resume"], "agy --resume " + session)
        self.assertIn(rows[0]["resume"], self.run_log("_preview", path))
        self.assertIn("Fix upload", self.run_log("--all", "--newest"))
        self.assertEqual(len(self.ids("--agent", "agy")), 2)

    def test_agy_transcripts(self):
        root = self.root / ".gemini/antigravity-cli"
        key = "a" * 64
        session = "12345678-1234-1234-1234-123456789012"
        other = "a" + session[1:]
        path = root / "conversations" / key / (session + ".pb")
        path.parent.mkdir(parents=True)
        path.write_bytes(b"\xff")
        for folder in (root / "brain" / key / session, root / "brain" / other):
            log = folder / ".system_generated/logs/transcript.jsonl"
            log.parent.mkdir(parents=True)
            steps = [{"type": kind, "created_at": f"2026-08-10T{hour}:00:00Z", "content": content}
                     for hour, kind, content in [(10, "USER_INPUT", "Fix the upload"),
                                                 (11, "PLANNER_RESPONSE", "Checked upload"),
                                                 (13, "USER_INPUT", "Resumed")]]
            log.write_text("".join(json.dumps(step) + "\n" for step in steps))
            log.with_name("transcript_full.jsonl").write_text(log.read_text())
        self.assertCountEqual(self.ids("--agent", "agy"), [session, other])
        opts = ["--all", "--agent", "agy", "--since", "2026-08-10 10:30", "--until", "2026-08-10 11:30"]
        self.assertCountEqual(self.ids(*opts, "--query", "checked"), [session, other])
        self.assertIn("Fix the upload", self.run_log("--table", *opts))
        self.assertIn("Checked upload", self.run_log("--turn", "2", log))
        self.assertIn("agy --resume " + session, self.run_log("--resume", *opts))

    def test_archived_codex(self):
        archive = self.root / ".codex/archived_sessions" / ("b" * 64)
        archive.mkdir(parents=True)
        self.files[2].rename(archive / "archived.jsonl")
        self.assertEqual(self.ids("--agent", "codex"), ["codex"])

    def test_project_agy(self):
        root = self.root / ".gemini/antigravity-cli"
        key = hashlib.sha256(os.fsencode(self.project)).hexdigest()
        session = "12345678-1234-1234-1234-123456789012"
        other = "a" + session[1:]
        for workspace, name in [(key, session), ("b" * 64, other)]:
            path = root / "conversations" / workspace / (name + ".pb")
            path.parent.mkdir(parents=True)
            path.write_bytes(b"\xff")

        def project_session():
            rows = json.loads(self.run_log("--json"))
            agy = [row for row in rows if row["agent"] == "agy"]
            self.assertEqual([row["id"] for row in agy], [session])
            self.assertEqual(agy[0]["cwd"], str(self.project))
            return agy[0]

        self.assertEqual(project_session()["title"], "AgY conversation " + session)
        log = root / "brain" / key / session / ".system_generated/logs/transcript.jsonl"
        log.parent.mkdir(parents=True)
        log.write_text(json.dumps({"type": "USER_INPUT", "content": "Fix the upload"}))
        self.assertEqual(project_session()["title"], "Fix the upload")
        log.write_text(json.dumps({"type": "USER_INPUT", "cwd": str(self.root), "content": "Other"}))
        self.assertEqual(self.run_log("--list", "--agent", "agy"), "")
        log = root / "brain" / ("b" * 64) / other / ".system_generated/logs/transcript.jsonl"
        log.parent.mkdir(parents=True)
        log.write_text(json.dumps({"type": "USER_INPUT", "cwd": str(self.project), "content": "Here"}))
        rows = json.loads(self.run_log("--json", "--agent", "agy"))
        self.assertEqual([row["id"] for row in rows], [other])
        rows = json.loads(self.run_log("--all", "--json", "--agent", "agy"))
        self.assertCountEqual([row["id"] for row in rows], [session, other])

    def test_sandbox_agy(self):
        root = self.root / ".gemini/antigravity-cli"
        key = "a" * 64
        session = "12345678-1234-1234-1234-123456789012"
        task = root / "brain" / key / session / "task.md"
        task.parent.mkdir(parents=True)
        task.write_text("# Sandbox task\n")
        path = root / "conversations" / key / (session + ".pb")
        path.parent.mkdir(parents=True)
        path.write_bytes(b"\\xff")
        self.assertEqual(self.ids("--agent", "agy"), [session])
        self.assertIn("Sandbox task", self.run_log("_preview", path))
        self.assertIn("agy --resume " + session, self.run_log("--all", "--resume"))

    def test_offsets_and_long_preamble(self):
        for agent, stamp in [("east", "2026-08-11T00:15:00.123+05:30"),
                             ("west", "2026-08-10T15:15:00-03:30")]:
            path = self.files[0].with_name(agent + ".jsonl")
            records = [{"type": "file-history-snapshot"}] * 100
            records.append({"type": "user", "timestamp": stamp, "cwd": str(self.project),
                            "message": {"content": "Long preamble"}})
            path.write_text("".join(json.dumps(r) + "\n" for r in records))
            self.assertIn("18:45:00", self.run_log("--turn", "1", path))
            self.assertIn("Long preamble", self.run_log("--full", path))
        self.assertCountEqual(self.ids("--since", "2026-08-10 18:45",
                                       "--until", "2026-08-10 18:45"), ["east", "west"])

    def test_agy_fallback_and_table(self):
        root = self.root / ".gemini/antigravity-cli"
        session = "12345678-1234-1234-1234-123456789012"
        path = root / "conversations" / (session + ".pb")
        path.parent.mkdir(parents=True)
        path.write_bytes(b"\xff")
        log = root / "brain" / session / ".system_generated/logs/transcript.jsonl"
        log.parent.mkdir(parents=True)
        for incomplete in ("", '{"type":"INCOMPLETE"}\n', '{"type":"USER_INPUT"', '{"type":"USER_INPUT"}'):
            log.write_text(incomplete)
            self.assertEqual(self.ids("--agent", "agy"), [session])
        title = "check the status of the latest deployment" + " please" * 20
        log.write_text(json.dumps({"type": "USER_INPUT", "created_at": "2026-08-10T10:00:00Z",
                                   "content": "<USER_REQUEST>\n" + title +
                                   "\n</USER_REQUEST>\n<ADDITIONAL_METADATA>hidden"}))
        self.assertEqual(self.ids("--agent", "agy", "--since", "-1h"), [])
        self.assertEqual(self.ids("--agent", "agy", "--query", "missing"), [])
        self.assertEqual(json.loads(self.run_log("--all", "--agent", "agy", "--json"))[0]["title"], title)
        for width in (80, 120, 180):
            table = self.run_log("--all", "--table", "--agent", "agy", env=dict(self.env, COLUMNS=str(width)))
            self.assertIn("agy --resume " + session, table)
            self.assertIn("check the status", table)
            self.assertIn("…", table)
            self.assertNotIn("<USER_REQUEST>", table)
            self.assertTrue(all(len(line) <= width for line in table.splitlines()))

    def test_activity_before_resume(self):
        for path in self.files:
            with path.open("a") as out:
                print(json.dumps({"type": "message", "timestamp": "2026-08-10T13:00:00Z",
                                  "message": {"role": "assistant", "content": "later"}}), file=out)
        bounds = ["--since", "2026-08-10 10:30", "--until", "2026-08-10 11:30"]
        self.assertEqual(self.ids(*bounds), ["pi"])
        self.assertIn("2026-08-10 11:00", self.run_log("--table", *bounds))
        self.assertEqual(self.ids("--since", "2026-08-10 12:15", "--until", "2026-08-10 12:45"), [])
        self.assertIn("later", self.run_log("--newest", *bounds))

    def test_last_activity_range(self):
        self.assertEqual(self.ids("--since", "2026-08-10 11:00",
                                  "--until", "2026-08-10 11:00"), ["pi"])
        self.assertEqual(self.ids("-S", "2026-08-11"), [])
        self.assertIn("First pi prompt", self.run_log("--newest", "-U", "2026-08-10 11:30"))
        now = time.time()
        for path, days in zip(self.files, [4, 2, 0.5]):
            stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - days * 86400))
            path.write_text(re.sub(r"2026-08-10T..:00:00.000Z", stamp, path.read_text()))
        self.assertEqual(self.ids("--since", "-3d"), ["codex", "pi"])
        self.assertEqual(self.ids("--since", "-3d", "--until", "-24h"), ["pi"])
        self.assertEqual(self.ids("-S", "-3d", "--agent", "codex"), ["codex"])
        for args in [("-3d",), ("--since", "-3x"), ("--since", "2026-02-29"), ("-S", "-1h", "-U", "-2h")]:
            with self.assertRaises(subprocess.CalledProcessError):
                self.ids(*args)

    def test_picker_cycles_agents_with_time_limit(self):
        with self.terminal_picker("--agent", "claude", "--until", "2026-08-10 11:00") as (fd, until):
            until(rb"1/1", screen_check=lambda screen: "First claude prompt" in str(screen.display))
            os.write(fd, b"\x1bf")
            until(rb"0/0")
            os.write(fd, b"\x1bf")
            until(rb"1/1", screen_check=lambda screen: "First pi prompt" in str(screen.display))
            os.write(fd, b"\x1bf")
            until(rb"0/0")
            os.write(fd, b"\x1bf")
            until(rb"2/2")

    def test_newest_first_and_complete_full_text_search(self):
        self.assertEqual(self.ids(), ["codex", "pi", "claude"])
        # AND terms can be in separate turns; middle/tool/thinking text matters.
        for query in ["toolonly", "deepthought CAFÉ", "needle finalanswer", "first finalanswer", "middle"]:
            self.assertEqual(self.ids("--query", query), ["codex"])
        self.assertEqual(self.ids("--query", "absent"), [])
        self.assertEqual(self.ids("--query", "first"), ["codex", "pi", "claude"])
        self.assertEqual(self.ids("--agent", "pi", "--query", "first"), ["pi"])
        self.assertLess(len(self.run_log("--all", "--list")), 2000)
        rows = self.run_log("--list", self.files[2]).splitlines()
        self.assertEqual([int(r.split("\t")[0]) for r in rows], [4, 3, 2, 1])
        for row in rows:
            self.assertIn(row.split("\t")[-1][:20], self.run_log("--turn", row.split("\t")[0], self.files[2]))
        self.assertIn("First codex", self.run_log("--turn", "1", self.files[2]))
        self.assertIn("FinalAnswer", self.run_log("--turn", "-1", self.files[2]))
        # Turn search keeps the numbers and starts each row near the match.
        rows = self.run_log("--list", "--query", "needle", self.files[2]).splitlines()
        self.assertEqual([r.split("\t")[0] for r in rows], ["3"])
        self.assertTrue(rows[0].split("\t")[-1].startswith("ToolOnly needle"))
        # Metadata such as the agent, the cwd or the date does not match.
        self.assertEqual(self.ids("--query", "spaces"), [])
        self.assertEqual(self.ids("--query", "2026-08-10"), [])

    def test_codex_rendering_has_no_stale_warning(self):
        warning = ("The Codex reader is built from the published rollout format and has "
                   "not been checked against a real session.")
        env = dict(self.env)
        env.pop("NO_COLOR", None)
        for command in ["--full", "_preview"]:
            for color in ["always", "never"]:
                with self.subTest(command=command, color=color):
                    output = self.run_log(command, self.files[2], f"--color={color}", env=env)
                    self.assertIn("FinalAnswer", output)
        # Remove the generated warning, not matching text in real messages.
        with self.files[2].open("a") as out:
            out.write(json.dumps({"type": "response_item", "payload": {
                "type": "message", "role": "assistant", "content": warning}}) + "\n")
        self.assertEqual(self.run_log("--full", self.files[2]).count(warning), 1)

    def test_pi_system_sections_are_visible_and_searchable(self):
        path = self.files[1]
        sections = {"addendum": "Inspect code before edits.",
                    "project_context": "Use concise comments.", "empty": "", "removed": None}
        with path.open("a") as out:
            out.write(json.dumps({"type": "message", "message": {
                "role": "system", "content": "", "sections": sections}}) + "\n")
        self.assertEqual(self.ids("--query", "Inspect code"), ["pi"])
        self.assertIn("Inspect code", self.run_log("--list", path))
        for args in [("--full", path), ("--full", path, "--no-tools"), ("--turn", "2", path),
                     ("_preview", path, "--expanded")]:
            output = self.run_log(*args)
            for text in ["addendum:", "Inspect code before edits.",
                         "project_context:", "Use concise comments."]:
                self.assertIn(text, output)
        self.assertNotIn("Inspect code", self.run_log("_preview", path))

    def test_reads_track_append_rewrite_truncate_replace_and_delete(self):
        path = self.files[0]
        original = path.read_text()
        self.ids()
        # Complete the last record after an interrupted write.
        appended = json.dumps({"type": "user", "timestamp": "2026-08-11T10:00:00.000Z",
                               "message": {"content": "AppendedNeedle"}})
        with path.open("a") as out:
            out.write(appended[:-5])
        self.assertEqual(self.ids("--query", "AppendedNeedle"), [])
        with path.open("a") as out:
            out.write(appended[-5:] + "\n")
        self.assertEqual(self.ids(), ["claude", "codex", "pi"])
        self.assertEqual(self.ids("--query", "AppendedNeedle"), ["claude"])
        self.assertIn("AppendedNeedle", self.run_log("--turn", "2", path))
        self.assertIn("AppendedNeedle", self.run_log("--full", path))
        # Same length and restored mtime must still show the edited source.
        before = path.stat()
        path.write_text(path.read_text().replace("AppendedNeedle", "ReplacedNeedle"))
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
        self.assertEqual(self.ids("--query", "AppendedNeedle"), [])
        self.assertEqual(self.ids("--query", "ReplacedNeedle"), ["claude"])
        self.assertIn("ReplacedNeedle", self.run_log("--turn", "2", path))
        self.assertNotIn("AppendedNeedle", self.run_log("--full", path))
        path.write_text(original)
        self.assertEqual(self.ids("--query", "ReplacedNeedle"), [])
        replacement = path.with_suffix(".replacement")
        replacement.write_text(original.replace("First claude", "Other claude"))
        replacement.replace(path)
        self.assertEqual(self.ids("--query", "Other claude"), ["claude"])
        path.unlink()
        self.assertEqual(self.ids(), ["codex", "pi"])

    def test_pi_and_claude_picker_titles(self):
        setup = "# AGENTS.md instructions\n\n<INSTRUCTIONS>SetupNeedle</INSTRUCTIONS>"
        for agent, path in zip(["claude", "pi"], self.files):
            records = [json.loads(line) for line in path.read_text().splitlines()]
            user = records.pop()

            def message(content):
                return dict(user, message={"role": "user", "content": content})

            if agent == "claude":
                records.append(dict(message("Internal note"), isMeta=True))
                records.append(dict(message("Summary"), isCompactSummary=True))
                records.append(message("This session is being continued from a previous conversation "
                                       "that ran out of context. Summary of previous work."))
                records.append(message([{"type": "tool_result", "content": "Tool output"}]))
            else:
                records.append({"type": "message", "message": {"role": "system",
                                "sections": {"project_context": "System instructions"}}})
            records.append(message("<task-notification>Job done</task-notification>"))
            records.append(message(setup))
            records.append(message([{"type": "text", "text": "<system-reminder>Note</system-reminder>"},
                                    {"type": "image", "data": "example"},
                                    {"type": "text", "text": setup + "\nFirst request"}]))
            records.append(message("Later request"))
            if agent == "claude":
                records.append({"type": "ai-title", "aiTitle": "Generated title"})
            for fallback in [False, True]:
                with self.subTest(agent=agent, fallback=fallback):
                    data = ([42] if fallback else []) + records
                    path.write_text("\n".join(map(json.dumps, data)) + "\n")
                    _, _, rows = self.capture_picker(["--agent", agent])
                    self.assertEqual(rows[0].split("\t")[2], "First request")
                    self.assertEqual(self.ids("--agent", agent, "--query", "SetupNeedle"), [agent])
                    self.assertIn("SetupNeedle", self.run_log("--full", path))

    def test_claude_local_commands_do_not_set_the_title(self):
        path = self.files[0]
        user = json.loads(path.read_text())
        clear = ("<command-name>/clear</command-name> <command-message>clear</command-message> "
                 "<command-args></command-args>")
        for fallback in [False, True]:
            with self.subTest(fallback=fallback):
                records = [42] if fallback else []
                for content in [clear, "<local-command-caveat>Note</local-command-caveat>",
                                "<local-command-stdout>Cleared</local-command-stdout>"]:
                    records.append(dict(user, message={"content": content}))
                path.write_text("\n".join(map(json.dumps, records)) + "\n")
                self.assertEqual(self.ids("--agent", "claude"), [])
                self.assertIn("(no user request yet)", self.run_log("--list", "--include-empty", "--agent", "claude"))
                with path.open("a") as out:
                    content = [{"type": "text", "text": clear + "\nTest the Android app"}]
                    out.write(json.dumps(dict(user, message={"content": content})) + "\n")
                _, _, rows = self.capture_picker(["--agent", "claude", "--query", "/clear"])
                self.assertEqual(rows[0].split("\t")[2], "Test the Android app")
                self.assertIn(clear, self.run_log("--full", path))

    def test_codex_titles_use_requests_not_injected_setup(self):
        path = self.files[2]
        meta = json.loads(path.read_text().splitlines()[0])
        agents = "# AGENTS.md instructions for /tmp/project\n\n<INSTRUCTIONS>\nSetupOnlyNeedle\n</INSTRUCTIONS>"
        no_path = agents.replace(" for /tmp/project", "")
        context = "<environment_context>\n<cwd>/tmp/project</cwd>\n</environment_context>"
        instructions = "<user_instructions>\nMoreSetupOnly\n</user_instructions>"

        def message(content):
            return {"type": "response_item", "payload": {
                "type": "message", "role": "user", "content": content}}

        def blocks(*texts):
            return [{"type": "input_text", "text": text} for text in texts]

        cases = [
            ([blocks(no_path, context), "First prompt", "Later prompt"], "First prompt"),
            ([no_path + context + "\nActual request"], "Actual request"),
            (["# AGENTS.md instructions\nWrite these"], "# AGENTS.md instructions Write these"),
            ([agents, context, instructions, "Fix preview scrolling", "A later request"],
             "Fix preview scrolling"),
            ([blocks(agents, context), blocks("Search", "Café bodies")], "Search Café bodies"),
            ([blocks(agents, context, "Make scrolling work")], "Make scrolling work"),
            ([agents + "\n" + context + "\nActual request in the same block"],
             "Actual request in the same block"),
            (["<environment_context>\nIncomplete setup", "Keep this request"], "Keep this request"),
            ([blocks("<environment_context>\nIncomplete", "Real request")], "Real request"),
            ([agents, context], "(no user request yet)"),
            (["Explain <environment_context> and AGENTS.md instructions"],
             "Explain <environment_context> and AGENTS.md instructions"),
            (["# AGENTS.md instructions for a new project\nPlease help write them"],
             "# AGENTS.md instructions for a new project Please help write them"),
            (["```xml\n<environment_context>\n```\nExplain this"],
             "```xml <environment_context> ``` Explain this"),
            (["# Context from my IDE setup:\n## Open tabs:\n- file.rs\n\n## My request for Codex:\nFix the parser"],
             "Fix the parser"),
            ([[{"type": "input_image", "image_url": "data:example"}], "Describe this image"],
             "Describe this image"),
        ]
        for contents, expected in cases:
            # Valid unusual JSON exercises the full-parser fallback as well as
            # the fast metadata projection; they must choose the same title.
            for fallback in [False, True]:
                with self.subTest(expected=expected, fallback=fallback):
                    records = ([42] if fallback else []) + [meta, *map(message, contents)]
                    path.write_text("\n".join(map(json.dumps, records)) + "\n")
                    rows = self.run_log("--all", "--include-empty", "--agent", "codex", "--list").splitlines()
                    self.assertEqual(len(rows), 1)
                    self.assertTrue(rows[0].split("\t")[0].endswith(expected), rows[0])
                    self.assertIn(f"# {expected}\n", self.run_log("--full", path))

        # Filtering title candidates must not remove setup from search, turns
        # or exported text. Users can include setup-only conversations.
        path.write_text("\n".join(map(json.dumps, [meta, message(agents), message(context)])) + "\n")
        self.assertEqual(self.ids("--query", "SetupOnlyNeedle"), [])
        self.assertEqual(self.ids("--include-empty", "--query", "SetupOnlyNeedle"), ["codex"])
        self.assertIn("SetupOnlyNeedle", self.run_log("--full", path))
        self.assertIn("SetupOnlyNeedle", self.run_log("--turn", "1", path))
        self.assertIn("(no user request yet)", self.run_log("--all", "--include-empty", "--list"))
        with path.open("a") as out:
            out.write(json.dumps(message("A newly arrived request")) + "\n")
        self.assertIn("A newly arrived request", self.run_log("--all", "--list"))
        self.assertEqual(self.ids("--query", "SetupOnlyNeedle"), ["codex"])
        self.assertFalse((self.root / "cache").exists())

    def test_no_persistent_cache_is_created_or_used(self):
        self.ids()
        self.assertFalse((self.root / "cache").exists())
        self.assertFalse((self.root / ".cache").exists())
        self.assertEqual(self.ids("--query", "toolonly"), ["codex"])
        self.run_log("--full", self.files[2])
        self.run_log("--list", self.files[2])
        self.run_log("--turn", "4", self.files[2])
        self.assertFalse((self.root / "cache").exists())
        unavailable = self.root / "not-a-directory"
        unavailable.touch()
        env = dict(self.env, XDG_CACHE_HOME=str(unavailable))
        self.assertEqual(self.ids(env=env), ["codex", "pi", "claude"])
        self.assertIn("FinalAnswer", self.run_log("--turn", "4", self.files[2], env=env))

    def test_picker_reads_sources_directly_and_creates_no_runtime_files(self):
        bindir = self.root / "bin"
        bindir.mkdir()
        fake = bindir / "fzf"
        fake.write_text(f"#!{sys.executable}\n" + '''import os, subprocess, sys
from pathlib import Path
rows = sys.stdin.read().replace("\\0", "\\n").splitlines()
assert not list(Path(os.environ["XDG_RUNTIME_DIR"]).iterdir())
path = os.environ["TEST_TRANSCRIPT"]
binary = os.environ["TEST_BINARY"]
def run(*args):
    return subprocess.check_output([binary, *args], text=True)
assert "FinalAnswer" in run("--turn", "4", path)
assert "ToolOnly" in run("--full", path)
assert "ToolOnly" not in run("--full", path, "--no-tools")
source = Path(path)
before = source.stat()
source.write_text(source.read_text().replace("FinalAnswer", "FreshAnswer"))
os.utime(source, ns=(before.st_atime_ns, before.st_mtime_ns))
assert "FreshAnswer" in run("--turn", "4", path)
assert "FinalAnswer" not in run("_preview", path)
assert run("_sessions", "--all", "--query", "freshanswer")
assert not run("_sessions", "--all", "--query", "finalanswer")
assert not Path(os.environ["XDG_CACHE_HOME"]).exists()
assert not list(Path(os.environ["XDG_RUNTIME_DIR"]).iterdir())
print("\\nid\\nall projects\\n" + rows[0])
''')
        fake.chmod(0o700)
        env = dict(self.env, PATH=str(bindir) + os.pathsep + self.env["PATH"],
                   TEST_TRANSCRIPT=str(self.files[2]), TEST_BINARY=BINARY)
        self.assertEqual(self.run_log("--all", env=env).strip(), "codex")
        self.assertFalse((self.root / "cache").exists())
        self.assertEqual(list(self.runtime.iterdir()), [])

    def test_metadata_is_complete_not_a_head_tail_sample(self):
        path = self.files[0]
        records = [json.loads(line) for line in path.read_text().splitlines()]
        records += [
            {"type": "ai-title", "aiTitle": "Superseded title"},
            {"type": "assistant", "timestamp": "2026-08-15T10:00:00Z",
             "message": {"model": "first-model", "content": "x" * 300000}},
            {"type": "ai-title", "aiTitle": "Middle title Café"},
            {"type": "assistant", "timestamp": "2026-08-12T10:00:00Z",
             "message": {"model": "later-model", "content": "y" * 300000}},
        ]
        path.write_text("\n".join(map(json.dumps, records)) + "\n{unfinished")
        rows = self.run_log("--all", "--list").splitlines()
        self.assertIn("First claude prompt", rows[0])
        self.assertEqual(self.ids("--query", "Middle title Café"), ["claude"])
        self.assertIn("2026-08-15", rows[0])
        header = self.run_log("--turn", "1", path)
        self.assertIn("Middle title Café", header)
        self.assertIn("first-model", header)
        self.assertNotIn("later-model", header)
        self.assertNotIn("Superseded title", header)

    def test_projection_falls_back_for_unusual_valid_json(self):
        path = self.files[0]
        # Duplicate fields and non-object records have the original reader's
        # semantics, even when they cannot use the borrowing projection.
        path.write_text('42\n{"type":"user","cwd":' + json.dumps(str(self.project))
                        + ',"timestamp":"2026-08-20T12:00:00Z",'
                        + '"message":null,"message":{"content":"FallbackTitle"}}\n')
        self.assertIn("FallbackTitle", self.run_log("--all", "--list"))
        self.assertIn("FallbackTitle", self.run_log("--turn", "1", path))

    def test_search_prefilter_never_drops_decoded_matches(self):
        path = self.files[2]
        texts = ['MiXeDCase', 'AB\bCD', 'AB\fCD', 'AB\x1b[31mCD',
                 'KING', 'İSTANBUL', 'a "quoted" word', 'Café', 'Back\\Slash']
        with path.open("a") as out:
            for value in texts:
                out.write(json.dumps({"type": "response_item", "payload": {
                    "type": "message", "role": "assistant", "content": value}}) + "\n")
        for query in ['mixedcase', 'abcd', 'king', 'istanbul', 'i̇stanbul',
                      '"quoted"', 'CAFÉ', 'Back\\Slash']:
            # Unicode lowercase of İ is i + combining dot, not plain i.
            expected = [] if query == 'istanbul' else ['codex']
            self.assertEqual(self.ids("--query", query), expected, query)
        # Raw JSON keys are not conversation text.
        self.assertEqual(self.ids("--query", "response_item"), [])

    def test_offsets_ignore_invalid_lines_and_paths_stay_valid(self):
        path = self.files[2]
        path.write_text("\nnot json\n" + path.read_text() + "{unfinished")
        self.run_log("--list", path)
        self.assertIn("FinalAnswer", self.run_log("--turn", "4", path))
        self.assertIn("DeepThought Café", self.run_log("--turn", "2", path))
        # Relative transcript paths must not leak into subsequent session listings.
        self.run_log("--turn", "1", self.files[0].name, cwd=self.files[0].parent)
        listed = self.run_log("--list", self.project)
        self.assertIn(str(self.files[0]), listed)
        self.assertEqual(self.run_log("--list", "."), listed)

    def capture_picker(self, args, mode="session"):
        bindir = self.root / "bin"
        bindir.mkdir(exist_ok=True)
        fake = bindir / "fzf"
        fake.write_text(f"#!{sys.executable}\n" + '''import json, os, sys
from pathlib import Path
rows = sys.stdin.read().replace("\\0", "\\n").splitlines()
Path(os.environ["CAPTURE"]).write_text(json.dumps([sys.argv[1:], rows]))
if os.environ["PICKER_MODE"] == "session":
    print("\\nid\\nthis project\\n" + rows[0])
else:
    print("\\nenter\\nturns\\n" + "\\n".join(reversed(rows[:2])))
''')
        fake.chmod(0o700)
        capture = self.root / "capture.json"
        env = dict(self.env, PATH=str(bindir) + os.pathsep + self.env["PATH"],
                   CAPTURE=str(capture), PICKER_MODE=mode)
        output = self.run_log(*args, env=env)
        return output, *json.loads(capture.read_text())

    def test_picker_reload_retains_scope_agent_and_literal_query(self):
        output, args, rows = self.capture_picker(["--agent", "codex", self.project])
        self.assertEqual(output.strip(), "codex")
        self.assertNotIn("ToolOnly", rows[0])
        binding = next(a for a in args if a.startswith("--bind=change:reload("))
        command = binding[len("--bind=change:reload("):-1]
        for query in ["toolonly", "$(touch pwned)", "it's absent", "no-match"]:
            result = subprocess.run(["sh", "-c", command.replace("{q}", shlex.quote(query))],
                                    env=dict(self.env, FZF_INPUT_LABEL="this project · codex "), cwd=self.root,
                                    capture_output=True, text=True, check=True)
            self.assertEqual(bool(result.stdout.strip()), query == "toolonly")
        self.assertFalse((self.root / "pwned").exists())
        # Widening the scope must persist over subsequent query changes.
        self.assertEqual(self.run_log("_sessions", "--query", "first", self.root,
                                         env=dict(self.env, FZF_INPUT_LABEL="all projects ")).count("\0"), 3)

    def test_session_titles_use_the_available_width(self):
        path = self.files[2]
        records = [json.loads(line) for line in path.read_text().splitlines()]
        title = "Long request " * 12 + "VisiblePast110 " + "more text " * 20 + "EndOfTitle"
        records[1]["payload"]["content"] = title
        path.write_text("\n".join(map(json.dumps, records)) + "\n")
        row = self.run_log("--all", "--list", "--agent", "codex").split("\t")[0]
        self.assertTrue(row.endswith(title), row)
        with self.terminal_picker("--agent", "codex", width=220) as (fd, until):
            initial = until(rb"1/1")
            self.assertIn(b"VisiblePast110", initial)
            self.assertIn("…".encode(), initial)
            self.assertNotIn(b"EndOfTitle", initial)
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 80, 0, 0))
            narrow = until(rb"1/1")
            self.assertNotIn(b"VisiblePast110", narrow)
            os.write(fd, b"\x1bw")  # Alt-W
            until(rb"EndOfTitle")
            os.write(fd, b"\x1bw")
            collapsed = until("…".encode())
            self.assertNotIn(b"EndOfTitle", collapsed)

    def test_optional_model_column_preserves_session_fields_and_reload(self):
        path = self.files[2]
        with path.open("a") as out:
            out.write(json.dumps({"type": "turn_context", "payload": {
                "model": "gpt-daybreak-blue-latest"}}) + "\n")
        self.assertEqual(self.ids("--query", "gpt-daybreak"), [])
        plain = self.run_log("--list").splitlines()[0].split("\t")
        shown = self.run_log("--list", "--show-model").splitlines()[0].split("\t")
        self.assertNotIn("gpt-daybreak", plain[0])
        self.assertIn("[gpt-daybreak-blue-latest]", shown[0])
        self.assertEqual(plain[1:4], shown[1:4])
        output, args, _ = self.capture_picker(["--agent", "codex", "--show-model"])
        self.assertEqual(output.strip(), "codex")
        binding = next(a for a in args if a.startswith("--bind=change:reload("))
        command = binding[len("--bind=change:reload("):-1]
        result = subprocess.run(["sh", "-c", command.replace("{q}", "toolonly")],
                                env=dict(self.env, FZF_INPUT_LABEL="all projects · codex "),
                                capture_output=True, text=True, check=True)
        self.assertIn("[gpt-daybreak-blue-latest]", result.stdout.split("\t")[4])
        self.assertIn("[?]", self.run_log("--list", "--show-model", "--agent", "claude"))

    def test_turn_rows_are_newest_first_and_printed_turns_chronological(self):
        output, args, rows = self.capture_picker([self.files[2]], mode="turn")
        self.assertIn("FinalAnswer", rows[0])
        self.assertLess(output.index("ToolOnly"), output.index("FinalAnswer"))
        # Real fzf, without a terminal: fuzzy matching must retain input order
        # even when a shorter older match would normally score higher.
        fzf = shutil.which("fzf")
        query_args = [a for a in args if a in ("--no-sort", "-i", "--ansi")]
        result = subprocess.run([fzf, *query_args, "--filter=needle"],
                                input="newest long needle text\nolder needle\n", text=True,
                                capture_output=True, env=self.env, check=True)
        self.assertEqual(result.stdout.splitlines()[0], "newest long needle text")

    def test_preview_omits_metadata_but_export_keeps_it(self):
        # Hide repeated metadata only in previews, not copied/exported text.
        body = self.run_log("_preview", self.files[2], "--turn", "5")
        self.assertIn("FinalAnswer", body)
        self.assertNotIn("session:", body)
        self.assertIn("session:", self.run_log("--turn", "4", self.files[2]))

    def test_rich_rendering_and_folding_for_all_agents(self):
        for name, path in zip(["claude", "pi", "codex"], self.files):
            with self.subTest(agent=name):
                records = [json.loads(line) for line in path.read_text().splitlines()]
                stamp = "2026-08-10T13:00:00Z"
                if name == "codex":
                    records += [
                        {"type": "turn_context", "payload": {"model": "TESTMODEL"}},
                        {"type": "response_item", "payload": {"type": "function_call",
                         "name": "TESTTOOL", "arguments": json.dumps({"command": "ls"})}},
                    ]
                    expected = ["DeepThought", "ToolOnly", "FinalAnswer", "TESTTOOL"]
                    hidden = ["DeepThought", "ToolOnly", '"command"']
                else:
                    call, result, argument = (("tool_use", "tool_result", "input") if name == "claude"
                                               else ("toolCall", "toolResult", "arguments"))
                    blocks = [{"type": "thinking", "thinking": "THINKMARK"},
                              {"type": call, "name": "TESTTOOL", argument: {"command": "ls"}},
                              {"type": "text", "text": "ANSWERMARK"}]
                    assistant = {"role": "assistant", "model": "TESTMODEL", "content": blocks}
                    tool_result = {"role": "user", "content": [{"type": result, "content": "RESULTMARK"}]}
                    empty_thinking = {"role": "assistant", "content": [
                        {"type": "thinking", "thinking": "", "signature": "HIDDENSIGNATURE"},
                        {"type": "text", "text": "TEXTONLYMARK"}]}
                    if name == "pi":
                        records.append({"type": "model_change", "provider": "test", "modelId": "TESTMODEL"})
                    records += [{"type": message["role"] if name == "claude" else "message",
                                 "timestamp": stamp, "message": message}
                                for message in [assistant, tool_result, empty_thinking]]
                    expected = ["THINKMARK", "ANSWERMARK", "RESULTMARK", "TESTTOOL", "TEXTONLYMARK"]
                    hidden = ["THINKMARK", "RESULTMARK", '"command"']
                path.write_text("\n".join(map(json.dumps, records)) + "\n")
                full = self.run_log("--full", path)
                folded = self.run_log("_preview", path)
                expanded = self.run_log("_preview", path, "--expanded")
                self.assertEqual(full, self.run_log("_page", path))
                for marker in expected:
                    self.assertIn(marker, full)
                    self.assertIn(marker, expanded)
                for marker in hidden:
                    self.assertNotIn(marker, folded)
                self.assertIn("▸", folded)
                self.assertIn("▾", expanded)
                self.assertIn('"command": "ls"', expanded)
                self.assertNotIn("HIDDENSIGNATURE", full)
                dialogue = self.run_log("--full", path, "--no-tools")
                self.assertNotIn("TESTTOOL", dialogue)
                self.assertNotIn("RESULTMARK", dialogue)
                self.assertNotIn("ToolOnly", dialogue)
                header = self.run_log("--turn", "1", path)
                self.assertTrue(header.startswith(f"# First {name} prompt\n"), header)
                self.assertIn(f"- session: {name}", header)
                self.assertRegex(header, r"\n- model: (test/)?TESTMODEL\n")
                self.assertIn("- when:", header)
                # Markdown would read the `*` in a tool call as emphasis.
                self.assertIn("```\n", full)
                self.assertEqual(full, self.run_log("--full", path, "--plain"))

    def test_context_folding_preserves_search_and_export(self):
        path = self.files[2]
        source = ("Visible before\n<skills_instructions>\nSkillSecret\n</skills_instructions>\n"
                  "<environment_context>\n<cwd>/tmp/example</cwd>\n</environment_context>\n"
                  "<permissions instructions>\nPermissionSecret\n</permissions>\nVisible after")
        with path.open("a") as out:
            out.write(json.dumps({"type": "response_item", "payload": {
                "type": "message", "role": "user", "content": source}}) + "\n")
        folded = self.run_log("_preview", path, "--turn", "6")
        expanded = self.run_log("_preview", path, "--turn", "6", "--expanded")
        for label in ["Skills", "Environment", "Permissions"]:
            self.assertIn(f"▸ {label}", folded)
            self.assertIn(f"▾ {label}", expanded)
        for marker in ["SkillSecret", "PermissionSecret"]:
            self.assertNotIn(marker, folded)
            self.assertIn(marker, expanded)
            self.assertEqual(self.ids("--query", marker), ["codex"])
        self.assertIn("Cwd: /tmp/example", expanded)
        self.assertNotIn("<skills_instructions>", expanded)
        self.assertIn("Visible before", folded)
        self.assertIn("Visible after", folded)
        self.assertIn(source, self.run_log("--full", path))
        self.assertEqual(self.run_log("--full", path), self.run_log("_page", path))
        self.assertFalse((self.root / "cache").exists())
        self.assertEqual(list(self.runtime.iterdir()), [])

    def test_toggles_keep_state_in_the_label_and_quote_paths(self):
        path = self.project / "literal$(touch pwned) ' transcript.jsonl"
        path.write_text(self.files[2].read_text())
        toggle = lambda word, prompt: self.run_log("_toggle", word, env=dict(self.env, FZF_INPUT_LABEL=prompt))
        self.assertEqual(toggle("dialogue", "turns "), "change-input-label( turns · dialogue )")
        self.assertEqual(toggle("dialogue", "turns · dialogue "), "change-input-label( turns )")
        self.assertEqual(toggle("all", "this project · fuzzy "), "change-input-label( all projects · all agents · fuzzy )")
        self.assertEqual(toggle("fuzzy", "turns "),
                         "change-input-label( turns · fuzzy )+unbind(change)+enable-search")
        self.assertEqual(toggle("fuzzy", "turns · fuzzy "),
                         "change-input-label( turns )+rebind(change)+disable-search")
        accept = self.run_log("_accept", "enter", env=dict(self.env, FZF_INPUT_LABEL="turns · details "))
        self.assertEqual(accept, "print(enter)+print(turns · details)+accept")
        _, args, _ = self.capture_picker([path], mode="turn")
        self.assertIn("--bind=alt-g:last,alt-G:first", args)
        binding = next(a for a in args if a.startswith("--bind=change:reload("))
        command = binding[len("--bind=change:reload("):-1]
        for prompt, query, tools in [("turns ", "", True), ("turns · dialogue ", "", False),
                                     ("turns ", "finalanswer", False),
                                     ("turns · fuzzy ", "finalanswer", True)]:
            with self.subTest(prompt=prompt, query=query):
                rows = subprocess.check_output(["sh", "-c", command.replace("{q}", shlex.quote(query))],
                                               env=dict(self.env, FZF_INPUT_LABEL=prompt), cwd=self.project, text=True)
                self.assertEqual("ToolOnly" in rows, tools)
                self.assertEqual(rows.splitlines()[0].split("\t")[0], "5")
        paged = self.run_log("_page", path, env=dict(self.env, FZF_INPUT_LABEL="turns · dialogue "))
        self.assertNotIn("ToolOnly", paged)
        self.assertFalse((self.project / "pwned").exists())

    def test_terminal_output_renders_markdown_and_pages_the_conversation(self):
        log = self.root / "glow.log"
        self.env["GLOW_LOG"] = str(log)
        path = self.files[2]
        for args, glow in [(["--full", path], "-p -"), (["_page", path], "-p -"),
                           (["--turn", "1", path], "-"), (["--full", "--plain", path], None)]:
            with self.subTest(args=args), self.terminal_picker(*args) as (fd, until):
                until(rb"# First codex prompt[\s\S]*First codex prompt")
                self.assertEqual(log.read_text().splitlines() if log.exists() else [],
                                 [glow] if glow else [])
                log.unlink(missing_ok=True)
        with self.terminal_picker(path) as (fd, until):
            until(rb"4/4")
            os.write(fd, b"\x0f")  # Ctrl-O prints the whole conversation.
            printed = until(rb"# First codex prompt[\s\S]*FinalAnswer")
            self.assertIn(b"ToolOnly", printed)
            self.assertEqual(log.read_text(), "-\n")

    def test_colour_sanitization_errors_and_broken_pipes(self):
        path = self.files[0]
        records = [json.loads(line) for line in path.read_text().splitlines()]
        records[0]["message"]["content"] = "before \x1b[1mBOLD\x1b[0m after"
        records.append({"type": "ai-title", "aiTitle": "t \x1b[36mCOLOUR\x1b[0m x"})
        path.write_text("\n".join(map(json.dumps, records)) + "\n")
        env = dict(self.env)
        env.pop("NO_COLOR", None)
        for flags in [["--list"], ["--full"], ["--turn", "1"]]:
            output = self.run_log(*flags, path)
            self.assertNotIn("\x1b", output)
            self.assertIn("before BOLD after", output)
        self.assertIn("t COLOUR x", self.run_log("--full", path))
        self.assertIn("\x1b", self.run_log("--turn", "1", path, "--color=always", env=env))
        self.assertNotIn("\x1b", self.run_log("--turn", "1", path, "--color=always"))
        result = subprocess.run([BINARY, "--turn", "99", str(path)], env=self.env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        with subprocess.Popen([BINARY, "--list", str(path)], env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            proc.stdout.close()
            self.assertEqual(proc.wait(), 0)
            self.assertEqual(proc.stderr.read(), b"")
        path.write_text('{"type":"started","key":"not-a-session"}\n')
        self.assertIn("unrecognised format", self.run_log("--full", path))

    def test_native_and_sandbox_sessions_in_same_directory(self):
        name = str(self.project).replace("/", "-").replace(".", "-")
        for path, native in zip(self.files, [name, "--" + name[1:] + "--", "2026"]):
            root = path.parents[1] if path != self.files[2] else path.parents[3]
            for folder in (native, "a" * 64):
                copy = root / folder / path.name
                copy.parent.mkdir(parents=True, exist_ok=True)
                copy.write_bytes(path.read_bytes())
        rows = json.loads(self.run_log("--json"))
        self.assertCountEqual([row["agent"] for row in rows], ["claude", "pi", "codex"] * 3)

    def test_scope_matches_recorded_cwd_not_directory_name(self):
        other = self.root / "other-project"
        other.mkdir()
        path = self.files[0].with_name("elsewhere.jsonl")
        path.write_text(self.files[0].read_text().replace(str(self.project), str(other)))
        self.assertEqual(len(self.run_log("--list").splitlines()), 3)
        self.assertEqual(self.run_log("--list"), self.run_log("--list", "."))
        self.assertEqual(len(self.run_log("--all", "--list").splitlines()), 4)
        self.assertIn("elsewhere", self.run_log("--list", other))

    def test_directory_with_agent_stores_lists_its_conversations(self):
        # Like the sessions/ that ~/Work/evals keeps from a run: a home with
        # the directories of the agents, and conversations of another cwd.
        run = self.root / "runs" / "task" / "run" / "sessions"
        for name in ("claude", "pi"):
            source = self.files[["claude", "pi", "codex"].index(name)]
            target = run / source.relative_to(self.root)
            target.parent.mkdir(parents=True)
            target.write_text(source.read_text().replace(str(self.project), "/tmp/evals-x/workspace")
                              .replace(f"First {name} prompt", f"Run {name} prompt"))
        rows = self.run_log("--list", run).splitlines()
        self.assertEqual(len(rows), 2)
        self.assertEqual(self.run_log("--list", cwd=run), "")
        self.assertTrue(all(str(run) in row for row in rows))
        self.assertEqual(self.run_log("_sessions", run, "--query", "pi prompt").count("\0"), 1)
        self.assertEqual(self.run_log("_sessions", run, "--query", "First").splitlines(), [])
        # A project directory keeps its scope.
        self.assertEqual(len(self.run_log("--list", self.project).splitlines()), 3)

    @contextlib.contextmanager
    def terminal_picker(self, *args, width=160, height=40):
        """A real fzf terminal, isolated from the user's transcripts/settings."""
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.project)
            env = dict(self.env, TERM="xterm-256color", SHELL=shutil.which("sh"))
            os.execve(BINARY, [BINARY, *map(str, args)], env)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))
        screen = pyte.Screen(width, height)
        stream = pyte.ByteStream(screen)

        def read_until(pattern, timeout=8, screen_check=None):
            output = b""
            plain = b""
            matched = False
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if not select.select([fd], [], [], 0.1)[0]:
                    if matched:
                        return plain
                    continue
                try:
                    chunk = os.read(fd, 65536)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                # fzf can send two cursor queries in one read or split a query across reads.
                queries = (output[-3:] + chunk).count(b"\x1b[6n")
                output += chunk
                stream.feed(chunk)
                for _ in range(queries):
                    os.write(fd, b"\x1b[1;1R")
                plain = re.sub(rb"\x1b\[[0-?]*[ -/]*[@-~]", b"", output)
                matched = bool(re.search(pattern, plain)) and (screen_check is None or screen_check(screen))
            if matched:
                return plain
            shown = "\n".join(screen.display) if screen_check else repr(output[-3000:])
            self.fail(f"terminal did not satisfy {pattern!r}:\n{shown}")

        try:
            yield fd, read_until
        finally:
            waited, _ = os.waitpid(pid, os.WNOHANG)
            if waited != pid:
                os.kill(pid, signal.SIGTERM)
                os.waitpid(pid, 0)
            os.close(fd)

    def test_real_terminal_preview_scrolling_and_full_body_search(self):
        path = self.files[2]
        with path.open("a") as out:
            out.write(json.dumps({"type": "response_item", "payload": {
                "type": "message", "role": "assistant", "content":
                "\n".join(f"ScrollLine{i:03d}" for i in range(180))}}) + "\n")
        # Wide screens split side-by-side; narrow screens put preview below.
        for width in [160, 80]:
            with self.subTest(width=width), self.terminal_picker(path, width=width) as (fd, until):
                position = None
                def preview_position(screen):
                    nonlocal position
                    rows = [[(match.start(), int(match[1]))
                             for match in re.finditer(r"ScrollLine(\d{3})", line)]
                            for line in screen.display]
                    # Preview lines share a column; the list has a one-line snippet.
                    for row, matches in enumerate(rows[:-1]):
                        for column, number in matches:
                            if (column, number + 1) in rows[row + 1]:
                                position = (number, -row)
                                return position
                    return (-1, 0)

                until(rb"ScrollLine000", screen_check=lambda screen: preview_position(screen)[0] == 0)
                start = position
                os.write(fd, b"\x1b[6~")  # Page Down, not next result
                until(rb"ScrollLine", screen_check=lambda screen: preview_position(screen) > start)
                os.write(fd, b"\x1b[5~")  # Page Up
                until(rb"ScrollLine000", screen_check=lambda screen: preview_position(screen) == start)
                # One step can remove a blank line above the first content line.
                os.write(fd, f"\x1b[<65;{width - 10};30M".encode())
                until(rb"ScrollLine", screen_check=lambda screen: preview_position(screen) > start)
                previous = position
                os.write(fd, b"\x1b[1;2B")  # Shift-Down: another preview line
                until(rb"ScrollLine", screen_check=lambda screen: preview_position(screen) > previous)
                # A match far beyond the clipped snippet must still be found.
                os.write(fd, b"ScrollLine179")
                until(rb"1/1")
                os.write(fd, b"\x1f")  # Ctrl-/
                until(rb"show/hide tools")
                os.write(fd, b"\x1bOP")  # F1 closes the same help.
                os.write(fd, b"\r")
                until(rb"session: codex[\s\S]*ScrollLine179")

    def test_real_terminal_optional_session_preview(self):
        with self.terminal_picker("--all") as (fd, until):
            initial = until(rb"3/3")
            self.assertNotIn(b"DeepThought", initial)
            os.write(fd, b"\x1bp")  # Alt-P
            until(rb"thinking")
            os.write(fd, b"\x1be")  # Alt-E: reveal folded details
            until(rb"DeepThought")
            os.write(fd, b"\x1be")  # The same key collapses them again.
            collapsed = until("▸ thinking".encode())
            self.assertNotIn(b"DeepThought", collapsed)
            os.write(fd, b"\x1be")
            until(rb"DeepThought")
            os.write(fd, b"toolonly")
            until(rb"1/1")
            os.write(fd, b"\x1bi")  # Alt-I returns the same session
            until(rb"codex\r\n$")

    def test_session_search_shows_matching_passage(self):
        path = self.files[2]
        with path.open("a") as out:
            out.write(json.dumps({"type": "response_item", "payload": {
                "type": "message", "role": "assistant", "content":
                "İ" * 300 + " A useful Café reply " + "x" * 5000}}) + "\n")
        for fallback in [False, True]:
            if fallback:
                path.write_text("42\n" + path.read_text())
            row = self.run_log("_sessions", "--query", "needle useful", "--color=never")
            self.assertIn("First codex prompt", row)
            self.assertIn("A useful Café reply", row)
            self.assertLess(len(row), 600)
        with self.terminal_picker("--query", "needle", width=80) as (fd, until):
            initial = until(rb"buried in the middle")
            self.assertIn(b"First codex prompt", initial)
            os.write(fd, b"\x1bm")
            until(rb"buried in the middle")
            os.write(fd, b"\x15")
            until(rb"3/3", screen_check=lambda screen: "ToolOnly" not in str(screen.display))
            os.write(fd, b"finalanswer")
            until(rb"FinalAnswer")
            os.write(fd, b"\x1bi")
            until(rb"codex\r\n$")

    def test_reset_empty_session_picker(self):
        with self.terminal_picker("--agent", "pi", "--since", "2099-01-01",
                                  "--query", "absent", width=80) as (fd, until):
            initial = until(rb"No matching conversations")
            self.assertIn(b"alt-r reset filters", initial)
            os.write(fd, b"\x1br")
            until(rb"3/3", screen_check=lambda screen:
                  "all projects · all agents · all time" in str(screen.display)
                  and "2099" not in str(screen.display))
            os.write(fd, b"blankquery")
            until(rb"No matching conversations")
            os.write(fd, b"\x15")
            until(rb"3/3")

    def test_session_layout_and_search_hint(self):
        with self.terminal_picker("--since", "2026-08-10", width=80, height=24) as (fd, until):
            initial = until(rb"3/3")
            self.assertIn(b"Conversations", initial)
            self.assertIn(b"since 2026-08-10 00:00 UTC", initial)
            self.assertIn(b"Search full transcripts", initial)
            self.assertIn(b"alt-f agent", initial)
            self.assertNotIn(b"2026-08-10 12:00", initial)
            os.write(fd, b"\x1bm")
            until(rb"2026-08-10 12:00", screen_check=lambda screen: any(
                "First codex prompt" in line and "2026-08-10 12:00" in screen.display[i + 1]
                for i, line in enumerate(screen.display[:-1])))
            os.write(fd, b"\x13")
            until(rb"Search titles")
            os.write(fd, b"2026")
            until(rb"0/3")
            os.write(fd, b"\x15pi")
            until(rb"1/3")
            os.write(fd, b"\x1bi")
            until(rb"pi\r\n$")

    def test_real_terminal_model_toggle_help_and_search(self):
        with self.files[2].open("a") as out:
            out.write(json.dumps({"type": "turn_context", "payload": {
                "model": "gpt-daybreak-blue-latest"}}) + "\n")
        for flags in [[], ["--show-model"]]:
            with self.subTest(flags=flags), self.terminal_picker(*flags) as (fd, until):
                initial = until(rb"3/3")
                self.assertEqual(b"gpt-daybreak" in initial, bool(flags))
                os.write(fd, b"\x1bm")  # Alt-M
                toggled = until(rb"3/3")
                self.assertEqual(b"gpt-daybreak" in toggled, not flags)
                os.write(fd, b"\x1bh")
                until(rb"show/hide model")
                os.write(fd, b"\x1f")  # Ctrl-/ closes help opened with Alt-H.
                hidden = until(rb"3/3")
                self.assertNotIn(b"show/hide model", hidden)
                os.write(fd, b"?")  # Punctuation remains part of the query.
                until(rb"0/0")
                os.write(fd, b"\x15first codex")  # Ctrl-U clears the query.
                filtered = until(rb"1/1")
                self.assertEqual(b"gpt-daybreak-blue-latest" in filtered, not flags)
                os.write(fd, b"\x1bm")
                toggled = until(rb"1/1")
                self.assertEqual(b"gpt-daybreak-blue-latest" in toggled, bool(flags))
                os.write(fd, b"\x1bi")
                until(rb"codex\r\n$")
        with self.terminal_picker(width=80) as (fd, until):
            until(rb"3/3")
            os.write(fd, b"\x1b[B")  # Focus pi instead of the newest session.
            until(rb"First pi prompt")
            os.write(fd, b"\x1bm")
            until(rb"gpt-daybreak-blue-latest")
            os.write(fd, b"\x1bi")
            until(rb"pi\r\n$")

    def test_real_terminal_scope_shortcut_preserves_query_editing(self):
        path = self.files[0]
        records = [json.loads(line) for line in path.read_text().splitlines()]
        records[0]["cwd"] = str(self.root / "other-project")
        path.write_text("\n".join(map(json.dumps, records)) + "\n")
        with self.terminal_picker() as (fd, until):
            until(rb"2/2")
            os.write(fd, b"prompt")
            until(rb"2/2")
            os.write(fd, b"\x01First codex ")  # Ctrl-A inserts at the start.
            edited = until(rb"1/1")
            self.assertNotIn(b"all projects ", edited)
            os.write(fd, b"\x05\x15prompt")  # Ctrl-E, then Ctrl-U.
            until(rb"2/2")
            os.write(fd, b"\x1bs")  # Alt-S includes the other project.
            broadened = until(rb"3/3")
            self.assertIn(b"all projects ", broadened)
            os.write(fd, b"\x15claude")
            until(rb"1/1")
            os.write(fd, b"\x1bi")
            until(rb"claude\r\n$")

    def test_real_terminal_expand_collapse_and_search(self):
        path = self.files[2]
        content = ("Main request stays visible. " * 5 +
                   "\n<skills_instructions>\nExpandableSecret\n</skills_instructions>\nLast visible line")
        with path.open("a") as out:
            out.write(json.dumps({"type": "response_item", "payload": {
                "type": "message", "role": "user", "content": content}}) + "\n")
        for width in [80, 160]:
            with self.subTest(width=width), self.terminal_picker(path, width=width) as (fd, until):
                collapsed = until("▸ Skills".encode())
                self.assertNotIn(b"ExpandableSecret", collapsed)
                for _ in range(3):
                    os.write(fd, b"\x1be")
                    until(rb"ExpandableSecret")
                    os.write(fd, b"\x1be")
                    collapsed = until("▸ Skills".encode())
                    self.assertNotIn(b"ExpandableSecret", collapsed)
                os.write(fd, b"ExpandableSecret")
                until(rb"1/1")
                os.write(fd, b"\r")
                exported = until(rb"</skills_instructions>")
                self.assertIn(b"ExpandableSecret", exported)

    def test_turn_search_has_no_artificial_snippet_boundary(self):
        path = self.files[0]
        record = json.loads(path.read_text().splitlines()[0])
        record["message"]["content"] = "x" * 197 + "BoundaryNeedle" + "y" * 300
        path.write_text(json.dumps(record) + "\n")
        # The exact search shows the text near the match.
        row = self.run_log("_turns", path, "--query", "boundaryneedle", "--color=never")
        self.assertEqual(row.split("\t")[0], "1")
        self.assertLess(row.split("\t")[3].index("BoundaryNeedle"), 40)
        # The fuzzy search of fzf gets all the text.
        _, args, rows = self.capture_picker([path], mode="turn")
        options = [a for a in args if a.startswith(("--with-nth=", "--nth=")) or a in ("--delimiter=\t", "--ansi", "-i", "--no-sort")]
        result = subprocess.run(["fzf", *options, "--filter=BoundaryNeedle"], input="\n".join(rows),
                                text=True, capture_output=True, env=self.env, check=True)
        self.assertEqual(result.stdout.split("\t")[0], "1")
        result = subprocess.run(["fzf", *options, "--filter=user"], input="\n".join(rows),
                                text=True, capture_output=True, env=self.env)
        self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
