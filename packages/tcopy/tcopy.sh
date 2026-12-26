#!/usr/bin/env bash

set -euo pipefail

# @describe Copy text or stdin with tmux or OSC 52
# @arg text* Text to copy; with no arguments, read stdin

declare -a argc_text=()
eval "$(argc --argc-eval "$0" "$@")"

input() {
    if [ "${#argc_text[@]}" -gt 0 ]; then
        printf '%s' "${argc_text[*]}"
    else
        cat
    fi
}

if [ -n "${TMUX:-}" ]; then
    input | tmux load-buffer -w -
    exit
fi

encoded=$(input | base64 | tr -d '\n')

# Terminals cap how long an OSC string they will buffer (tmux included), and
# silently drop anything past it — say so rather than appearing to succeed.
if [ "${#encoded}" -gt 100000 ]; then
    echo "tcopy: payload is ${#encoded} bytes encoded; the terminal will likely truncate it" >&2
fi

osc52() { printf '\033]52;c;%s\007' "$1"; }

# Try the controlling terminal, fall back to stdout. Testing `[ -w /dev/tty ]`
# first would not work: the device node exists and is writable even when the
# process has no controlling terminal, where the open fails with ENXIO — so
# attempt the write and let it fail.
if ! { osc52 "$encoded" > /dev/tty; } 2>/dev/null; then
    osc52 "$encoded"
fi
