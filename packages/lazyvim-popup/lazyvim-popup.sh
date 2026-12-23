kind=${1:-}
file=${2:-}
args=()
if [[ -n "$file" ]]; then
    # A detached editor can be in insert mode. Return to normal mode before reload.
    file_esc=$(printf '%s' "$file" | sed "s/[ \t*?[{\`\$\\\\%#'\"|!<]/\\\\&/g")
    args=(--send-keys "C-\\" C-n ":edit! ${file_esc}" Enter --)
fi

editor=("$LAZYVIM_BIN")
if [[ "$kind" == capture ]]; then
    # Remove the previous capture buffer when the next capture replaces it.
    editor+=(--cmd 'autocmd BufReadPost tmux-capture.* setlocal bufhidden=wipe')
fi

exec tmux-popup-session "lazyvim${kind:+_${kind}}" "${args[@]}" \
    "$ENV_BIN" NVIM_POPUP=1 "${editor[@]}" ${file:+"$file"}
