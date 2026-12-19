# Usage: tmux-popup-session NAME COMMAND [ARG...]
# Hiding the popup detaches its client. Reuse the session until COMMAND exits.
name=$1
shift

# A detached popup can be the most recent window. Target the caller by session ID.
origin="\$${TMUX##*,}"
window_id=$(tmux display-message -t "$origin" -p '#{window_id}')
start_dir=$(tmux display-message -t "$origin" -p '#{pane_current_path}')

session="_${name}_${window_id#@}"

if ! tmux has-session -t "=${session}" 2>/dev/null; then
    # Use absolute paths. The command inherits the server environment.
    tmux new-session -d -s "${session}" -c "${start_dir}" "$@" \; \
        set-option -w remain-on-exit off \; \
        set-option status off \; \
        set-option prefix None
fi

exec env -u TMUX tmux -S "${TMUX%%,*}" attach-session -t "=${session}"
