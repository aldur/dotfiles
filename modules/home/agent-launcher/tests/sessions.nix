{ pkgs }:
pkgs.runCommand "agent-yolo-sessions" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  export HOME=$TMPDIR
  python3 ${../../codex/tests/test_session.py} ${../../codex/session.py}
  ln -s ${../../claude/session.py} session.py
  ln -s ${../../claude/claude-state.py} claude_state.py
  ln -s ${../login.py} login.py
  export PYTHONPATH=$PWD
  python3 ${../../claude/tests/test_session.py}
  python3 ${./test_login.py}
  touch "$out"
''
