# Usage: tmux-popup-session NAME [--send-keys KEY... --] [COMMAND [ARG...]]
# Hiding the popup detaches its client. Reuse the session until COMMAND exits.
name=$1
shift
keys=()
if [[ ${1:-} == --send-keys ]]; then
    shift
    while [[ $1 != -- ]]; do
        keys+=("$1")
        shift
    done
    shift
fi

# A detached popup can be the most recent window. Target the caller by session ID.
origin="\$${TMUX##*,}"
window_id=$(tmux display-message -t "$origin" -p '#{window_id}')
start_dir=$(tmux display-message -t "$origin" -p '#{pane_current_path}')

session="_${name}_${window_id#@}"

if ! tmux has-session -t "=${session}" 2>/dev/null; then
    # Use absolute paths. The command inherits the server environment.
    tmux new-session -d -s "${session}" -c "${start_dir}" "$@" \; \
        set-option -w remain-on-exit off \; \
        set-option status off
    # Keep the prefix in a shell so the same key can hide it.
    if (( $# )); then
        tmux set-option -t "$session" prefix None
    fi
elif (( ${#keys[@]} )); then
    tmux send-keys -t "=$session:" "${keys[@]}"
fi

exec env -u TMUX tmux -S "${TMUX%%,*}" attach-session -t "=${session}"
