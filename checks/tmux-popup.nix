{
  setup = ''
    export HOME=$TMPDIR \
      XDG_CONFIG_HOME=$TMPDIR/.config \
      XDG_DATA_HOME=$TMPDIR/.data \
      XDG_STATE_HOME=$TMPDIR/.state
    sock=$TMPDIR/tsock

    # Only the final attach can fail in a build without a terminal.
    open_popup() {
      local error
      local -x TMUX="$sock,0,0"
      if error=$("$@" 2>&1); then
        return 0
      fi
      if [[ "$error" != "open terminal failed:"* ]]; then
        echo "$error" >&2
        return 1
      fi
    }

    popup_session() {
      local name
      name=$(tmux -S "$sock" list-sessions -F '#{session_name}' | grep "^$1" || true)
      if [[ -z "$name" || "$name" == *$'\n'* ]]; then
        tmux -S "$sock" list-sessions >&2
        return 1
      fi
      echo "$name"
    }
  '';

  waitFor = what: cond: ''
    found=
    for attempt in {1..125}; do
      if ${cond}; then
        found=1
        break
      fi
      if (( attempt <= 5 )); then
        sleep 0.05
      else
        sleep 1
      fi
    done
    if [ -z "$found" ]; then
      echo "timed out waiting for: ${what}"
      tmux -S "$sock" list-sessions || true
      tmux -S "$sock" capture-pane -t "$session" -p || true
      exit 1
    fi
  '';
}
