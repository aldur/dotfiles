{
  lib,
  runCommand,
  writeText,
  writeShellApplication,
  tmux,
  tcopy,
  tmux-palette,
  tmux-popup-session,
  moreutils,
}:

let
  config =
    writeText "tmux.conf"
      (import ../modules/shared/programs/tmux.nix { inherit lib; }).extraConfig;

  # Inspect the capture while the popup is open.
  editor = writeShellApplication {
    name = "lazyvim-popup";
    text = ''
      test "$1" = capture
      test "$(stat -c %a "$2")" = 600
      grep -q 'palette test' "$2"
      echo "$2" > "$TMPDIR/capture-path"
      exit "''${EDITOR_STATUS:-0}"
    '';
  };
in
runCommand "tmux-palette-check"
  {
    nativeBuildInputs = [
      tmux
      tmux-palette
      tmux-popup-session
      moreutils
      editor
    ];
  }
  ''
    export HOME=$TMPDIR XDG_RUNTIME_DIR="$TMPDIR/runtime files"
    mkdir "$XDG_RUNTIME_DIR"
    sock="$TMPDIR/test socket"
    tmux -S "$sock" -f ${config} new-session -ds outer -n main cat
    export TMUX="$sock,0,0"
    trap 'tmux kill-server || true' EXIT

    test "$(tmux show -sv set-clipboard)" = external
    test "$(tmux show -sv get-clipboard)" = off
    ${lib.getExe tcopy} -- from arguments
    test "$(tmux show-buffer)" = 'from arguments'
    printf 'line 1\nline 2\n' > input
    ${lib.getExe tcopy} < input
    tmux save-buffer - | cmp input -

    tmux new-window -n notes cat
    tmux split-window cat
    panes=$(tmux list-panes -F '#{pane_pid}')
    tmux-palette hide
    test "$(tmux display -p -t outer '#W')" = main
    test "$(tmux display -p -t outer '#{E:HIDDEN_WINDOWS}')" = " 󰈉 1"
    tmux-palette hide
    tmux has-session -t outer
    FZF_DEFAULT_OPTS=--filter=notes tmux-palette restore
    test "$(tmux list-panes -t outer -F '#{pane_pid}')" = "$panes"
    test -z "$(tmux display -p -t outer '#{E:HIDDEN_WINDOWS}')"

    # A detached popup can be more recent than the caller.
    window=$(tmux display -p -t outer '#{window_id}')
    scratch="_scratch_''${window#@}"
    open_scratch() {
      local error
      if ! error=$(tmux-popup-session scratch 2>&1); then
        [[ "$error" == "open terminal failed:"* ]] || { echo "$error" >&2; return 1; }
      fi
    }
    open_scratch
    shell_pid=$(tmux display -p -t "=$scratch:" '#{pane_pid}')
    test -n "$shell_pid"
    test "$(tmux display -p -t "=$scratch:" '#{prefix}')" = "$(tmux show-options -gv prefix)"
    popups=("$scratch")
    for name in lazyvim lazyvim_capture taskmd lazygit; do
      session="_''${name}_''${window#@}"
      popups+=("$session")
      tmux new-session -ds "$session" cat
    done

    # The palette and the logger run in separate processes.
    wait_for_pane() {
      local actual
      for attempt in {1..200}; do
        actual=$(tmux display -p -t outer "$1")
        if [[ "$actual" == "$2" ]]; then
          return 0
        fi
        sleep 0.05
      done
      echo "Expected $1 to be '$2'. Got '$actual'." >&2
      tmux list-panes -a -F '#S #W #{pane_id} #{pane_pipe} #{@palette_logging}' >&2
      return 1
    }

    FZF_DEFAULT_OPTS=--filter=synchronize tmux-palette
    wait_for_pane '#{pane_synchronized}' 1
    [[ $(tmux display -p -t outer '#{E:window-status-current-format}') == *SYNC* ]]
    tmux select-window -t outer:main
    [[ $(tmux display -p -t outer '#{E:window-status-current-format}') != *SYNC* ]]
    [[ $(tmux display -p -t outer:notes '#{E:window-status-format}') == *SYNC* ]]
    tmux select-window -t outer:notes
    FZF_DEFAULT_OPTS=--filter=synchronize tmux-palette
    wait_for_pane '#{pane_synchronized}' 0
    [[ $(tmux display -p -t outer '#{E:window-status-current-format}') != *SYNC* ]]

    FZF_DEFAULT_OPTS=--filter=timestamped tmux-palette
    wait_for_pane '#{E:LOG_FLAG}' " ●"
    for session in "''${popups[@]}"; do
      test "$(tmux display -p -t "$session" '#{pane_pipe}')" = 0
    done
    tmux send-keys -t outer: 'palette test' Enter
    for attempt in {1..200}; do
      grep -q 'palette test' "$XDG_RUNTIME_DIR"/tmux-*.log.* && break
      sleep 0.05
    done
    tmux select-pane -t outer:.+
    test "$(tmux display -p -t outer '#{E:LOG_FLAG}')" = " ●"
    tmux select-pane -t outer:.+
    FZF_DEFAULT_OPTS=--filter=timestamped tmux-palette
    wait_for_pane '#{pane_pipe}:#{@palette_logging}' '0:'
    test -z "$(tmux display -p -t outer '#{E:LOG_FLAG}')"
    test "$(stat -c %a "$XDG_RUNTIME_DIR"/tmux-*.log.*)" = 600
    grep -q 'palette test' "$XDG_RUNTIME_DIR"/tmux-*.log.*

    tmux pipe-pane -t outer: 'cat >/dev/null'
    tmux-palette toggle-log
    test "$(tmux display -p -t outer '#{pane_pipe}')" = 1
    test -z "$(tmux display -p -t outer '#{E:LOG_FLAG}')"
    tmux pipe-pane -t outer:

    tmux-palette capture
    test -s "$TMPDIR/capture-path"
    test ! -e "$(cat "$TMPDIR/capture-path")"
    rm "$TMPDIR/capture-path"
    EDITOR_STATUS=2 tmux-palette capture && exit 1
    test -s "$TMPDIR/capture-path"
    test ! -e "$(cat "$TMPDIR/capture-path")"

    tmux-palette hide
    tmux new-window -t outer: -n spare cat
    tmux-palette hide
    FZF_DEFAULT_OPTS=--filter=no-such-window tmux-palette restore
    test "$(tmux display -p -t outer '#{E:HIDDEN_WINDOWS}')" = " 󰈉 2"

    other=$(tmux new-session -ds other -P -F '#{session_id}' cat)
    TMUX="$sock,0,''${other#\$}" FZF_DEFAULT_OPTS=--filter=spare tmux-palette restore
    test "$(tmux display -p -t other '#W')" = spare
    FZF_DEFAULT_OPTS=--filter=notes tmux-palette restore
    test "$(tmux display -p -t outer '#{window_id}')" = "$window"
    open_scratch
    test "$(tmux display -p -t "=$scratch:" '#{pane_pid}')" = "$shell_pid"
    tmux link-window -s "$window" -t other:3
    tmux unlink-window -t other:3
    for session in "''${popups[@]}"; do
      tmux has-session -t "=$session"
    done

    tmux kill-window -t "$window"
    for attempt in {1..200}; do
      test "$(tmux list-sessions -F '#S' | wc -l)" -eq 2 && break
      sleep 0.05
    done
    test "$(tmux list-sessions -F '#S' | sort)" = "$(printf 'other\nouter')"
    touch "$out"
  ''
