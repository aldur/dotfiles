import fcntl
import sys
from contextlib import redirect_stderr
from io import StringIO
from pathlib import Path
import subprocess
import tempfile
from unittest.mock import patch

import login


with tempfile.TemporaryDirectory() as home:
    credentials = Path(home) / "login.json"
    credentials.write_text("{}")
    with credentials.with_name("startup.lock").open("a") as lock, patch.object(login, "TIMEOUT", 0):
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            login._check_login(credentials, bool, ["test"])
        except TimeoutError as error:
            assert lock.name in str(error)
        else:
            raise AssertionError("The login lock did not time out")

    with patch("subprocess.run", side_effect=subprocess.TimeoutExpired("test", 30)):
        try:
            login._check_login(credentials, lambda _: True, ["test"])
        except TimeoutError as error:
            assert "login check timed out" in str(error)
        else:
            raise AssertionError("The login check did not time out")

    for invalid in ("[]", "null", "{", '{"token": []}'):
        credentials.write_text(invalid)
        try:
            login._check_login(credentials, lambda data: data.get("token").get("key"), ["test"])
        except ValueError as error:
            assert str(credentials) in str(error)
        else:
            raise AssertionError(invalid)

    calls = Path(home) / "calls"
    credentials.write_text('{"token": "original"}')
    probe = [sys.executable, "-c", """
from pathlib import Path
import sys
with Path(sys.argv[1]).open("a") as log:
    print("called", file=log)
if len(sys.argv) > 2:
    Path(sys.argv[2]).write_text('{"token": "new"}')
""", str(calls)]
    for retry, expected in ((False, 1), (True, 2)):
        calls.write_text("")
        login._check_login(credentials, bool, probe, lambda auth: retry)
        assert calls.read_text().splitlines() == ["called"] * expected
    calls.write_text("")
    login._check_login(credentials, bool, [*probe, str(credentials)], lambda auth: True)
    assert calls.read_text() == "called\n"

    with redirect_stderr(StringIO()) as errors:
        login._check_login(credentials, bool, [sys.executable, "-c", "exit(7)"])
    assert "status 7" in errors.getvalue()
