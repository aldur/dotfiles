umask 077
runtime_dir=${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}

# pipe-pane runs outside the client environment. Pass the server socket explicitly.
if [[ ${1:-} == log ]]; then
    log=$(mktemp "$runtime_dir/tmux-$3.log.XXXXXX")
    tmux -S "$2" set-option -p -t "$3" @palette_logging 1
    trap 'tmux -S "$2" set-option -pqu -t "$3" @palette_logging' EXIT
    tmux -S "$2" display-message -t "$3" -d 5000 "Logging to $log"
    ts '[%Y-%m-%d %H:%M:%S]' >> "$log"
    exit 0
fi

if [[ -z "${TMUX:-}" ]]; then
    echo "tmux-palette: must be run inside a tmux session" >&2
    exit 1
fi

# Use the caller's session even if a popup was active more recently.
origin="\$${TMUX##*,}"
case ${1:-} in
    toggle-log)
        if [[ $(tmux display-message -p -t "$origin" '#{pane_pipe}') == 0 ]]; then
            tmux pipe-pane -o -t "$origin:" 'tmux-palette log #{q:socket_path} #{pane_id}'
        elif [[ $(tmux show-options -pqv -t "$origin:" @palette_logging) == 1 ]]; then
            tmux pipe-pane -t "$origin:"
            tmux display-message -t "$origin" "Pane logging stopped"
        else
            tmux display-message -t "$origin" "Pane pipe already in use"
        fi
        exit 0
        ;;
    hide)
        if [[ $(tmux display-message -p -t "$origin" '#{session_windows}') == 1 ]]; then
            tmux display-message -t "$origin" "Cannot hide the last window"
        elif tmux has-session -t =_hidden 2>/dev/null; then
            tmux move-window -d -s "$origin:" -t =_hidden:
        else
            # Replace only the temporary window that new-session creates.
            placeholder=$(tmux new-session -d -s _hidden -P -F '#{window_id}' 'sleep 10')
            tmux move-window -dk -s "$origin:" -t "=_hidden:$placeholder"
        fi
        exit 0
        ;;
    restore)
        if ! tmux has-session -t =_hidden 2>/dev/null; then
            tmux display-message -t "$origin" "No hidden windows"
            exit 0
        fi
        choice=$(tmux list-windows -t =_hidden -F '#{window_id} #{window_name}  #{pane_current_path}' \
            | fzf --reverse --prompt='restore> ') || exit 0
        exec tmux move-window -s "=_hidden:${choice%% *}" -t "$origin:"
        ;;
    edit-selection)
        selection=$(mktemp "$runtime_dir/tmux-selection.XXXXXX")
        trap 'rm -f -- "$selection"' EXIT
        cat > "$selection"
        tmux display-popup -c "$2" -E -w 85% -h 70% -T ' Enter to copy · q to cancel ' \
            nvim -u NONE -i NONE -n --cmd 'set nomodeline' \
            -c 'set buftype=nofile' \
            -c 'noremap J gJ' \
            -c 'nnoremap q <Cmd>qa!<CR>' \
            -c 'nnoremap <CR> <Cmd>lua vim.fn.system({"tmux","load-buffer","-w","-"},table.concat(vim.fn.getline(1,"$"),"\n"))<CR><Cmd>qa!<CR>' \
            "$selection"
        exit 0
        ;;
    capture)
        capture=$(mktemp "$runtime_dir/tmux-capture.XXXXXX")
        trap 'rm -f -- "$capture"' EXIT
        tmux capture-pane -t "$origin:" -pJS - > "$capture"
        lazyvim-popup capture "$capture"
        exit 0
        ;;
    reload)
        # Do not attach to session 0 when Home Manager adds new-session.
        config=$(tmux display-message -p '#{config_files}')
        grep -v '^new-session' "$config" | tmux source-file -
        tmux display-message "Config reloaded"
        exit 0
        ;;
esac

# Each entry has a label and a tmux command.
entries=(
    $'Toggle timestamped pane logging\trun-shell -t "#{session_id}:" "tmux-palette toggle-log"'
    $'Capture pane → nvim\tdisplay-popup -t "#{session_id}:" -E -w 95% -h 95% "tmux-palette capture"'
    $'Lazygit (popup)\tdisplay-popup -t "#{session_id}:" -E -w 95% -h 95% lazygit-popup'
    $'Toggle synchronize-panes\tset-window-option -t "#{session_id}:" synchronize-panes'
    $'Toggle silence monitoring (10s)\tif-shell -F "#{E:monitor-silence}" { setw -t "#{session_id}:" monitor-silence 0 ; display-message "Silence monitoring off" } { setw -t "#{session_id}:" monitor-silence 10 ; display-message "Silence monitoring on (10s)" }'
    $'Kill other panes\tkill-pane -t "#{session_id}:" -a'
    $'Clear scrollback + screen\tsend-keys -t "#{session_id}:" C-l ; clear-history -t "#{session_id}:"'
    $'Rename window\tcommand-prompt -p "window:" "rename-window -t #{session_id}: %%"'
    $'Hide window\trun-shell -t "#{session_id}:" "tmux-palette hide"'
    $'Restore hidden window\tdisplay-popup -t "#{session_id}:" -E -w 60% -h 50% "tmux-palette restore"'
    $'Rename session\tcommand-prompt -p "session:" "rename-session -t #{session_id} %%"'
    $'Rename pane (sticky, empty clears)\tcommand-prompt -p "pane:" "set-option -p -t #{session_id}: @pane_name \'%%\'"'
    $'Toggle pane border labels\tif-shell -F "#{==:#{E:pane-border-status},off}" { set-window-option -t "#{session_id}:" pane-border-status bottom ; display-message "Pane border labels: on" } { set-window-option -t "#{session_id}:" pane-border-status off ; display-message "Pane border labels: off" }'
    $'Toggle status bar\tif-shell -F "#{==:#{status},on}" { set -g status off ; display-message "Status bar: off" } { set -g status on ; display-message "Status bar: on" }'
    $'Break pane to new window\tbreak-pane -s "#{session_id}:"'
    $'Layout: tiled (grid)\tselect-layout -t "#{session_id}:" tiled'
    $'Layout: even-horizontal\tselect-layout -t "#{session_id}:" even-horizontal'
    $'Layout: even-vertical\tselect-layout -t "#{session_id}:" even-vertical'
    $'Layout: main-horizontal\tselect-layout -t "#{session_id}:" main-horizontal'
    $'Layout: main-vertical\tselect-layout -t "#{session_id}:" main-vertical'
    $'Reload tmux config\trun-shell -t "#{session_id}:" "tmux-palette reload"'
    $'Show all keybindings\tdisplay-popup -t "#{session_id}:" -E -w 95% -h 95% "tmux list-keys | fzf --reverse --no-sort --prompt=\'keybind> \'"'
)

choice=$(printf '%s\n' "${entries[@]}" \
    | fzf -d $'\t' --with-nth=1 --reverse --prompt='tmux> ' \
          --preview 'echo {2}' --preview-window=down:1:wrap \
          --header='⏎ run · esc cancel')

[[ -z "$choice" ]] && exit 0

# The outer target selects the format context. Each command needs its own target.
tmux run-shell -b -t "$origin:" -C "${choice#*$'\t'}"
