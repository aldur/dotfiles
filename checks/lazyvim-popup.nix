# The tmux popup wrapper (packages/lazyvim-popup) drives a detached,
# per-window session it resolves from $TMUX — logic a build can exercise
# without a terminal. The attach at the end of the script is the one part
# that needs one, so each summon here ends in a failed attach; by then the
# part under test has already run.
#
# What this pins down:
#  * the first summon creates the per-window session and nvim comes up in
#    it with the FILE;
#  * the second summon reattaches and reloads the FILE from disk — from
#    normal mode, whatever mode the popup died in. A killed popup client
#    skips the `q` keymap, so nvim can sit in insert mode with unsaved
#    junk; the reload must not type the ex command into the buffer.
{
  lib,
  runCommand,
  tmux,
  callPackage,
  # The light build boots fastest and carries the popup keymap all the same.
  lazyvim-light,
}:

let
  popup = callPackage ../packages/lazyvim-popup {
    lazyvim-bin = lib.getExe' lazyvim-light "lazyvim-light";
  };

  inherit (import ./tmux-popup.nix) setup waitFor;
  waitForPane =
    pattern:
    waitFor pattern ''tmux -S "$sock" capture-pane -t "$session" -p | grep -aq ${lib.escapeShellArg pattern}'';
in
runCommand "lazyvim-popup-check"
  {
    nativeBuildInputs = [
      tmux
      popup
    ];
  }
  ''
    ${setup}

    # A session standing in for the window the popup covers. On a fresh
    # server it gets id $0 — as set in open_popup.
    tmux -S "$sock" new-session -d -s outer -x 80 -y 24 sleep 600

    printf 'original content\n' > "$TMPDIR/tmux-capture.first"

    # First summon: creates the session, then fails to attach (no tty).
    open_popup lazyvim-popup capture "$TMPDIR/tmux-capture.first"

    session=$(popup_session _lazyvim_capture_)

    ${waitForPane "original content"}

    # A user mid-edit when the popup client dies: insert mode, unsaved junk.
    tmux -S "$sock" send-keys -t "$session" i "user typing"

    printf 'fresh content\n' > "$TMPDIR/tmux-capture.first"

    # Second summon: the reattach branch reloads FILE, then fails to attach.
    open_popup lazyvim-popup capture "$TMPDIR/tmux-capture.first"

    ${waitForPane "fresh content"}
    if tmux -S "$sock" capture-pane -t "$session" -p | grep -aq "user typing"; then
      echo "reload left the insert-mode junk in the buffer"
      tmux -S "$sock" capture-pane -t "$session" -p
      exit 1
    fi

    # Each palette capture uses a new file.
    printf 'next capture\n' > "$TMPDIR/tmux-capture.second"
    open_popup lazyvim-popup capture "$TMPDIR/tmux-capture.second"
    ${waitForPane "next capture"}
    tmux -S "$sock" send-keys -t "$session" \
      ":call writefile([string(bufexists('$TMPDIR/tmux-capture.first'))], '$TMPDIR/result')" Enter
    for attempt in {1..100}; do
      test -s "$TMPDIR/result" && break
      sleep 0.05
    done
    test "$(cat "$TMPDIR/result")" = 0

    tmux -S "$sock" kill-server || true
    touch $out
  ''
