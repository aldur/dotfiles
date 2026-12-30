online=$1 refresh=$2 mode=$3
shift 3
profile=.claude.json
if [ "$mode" != host ]; then
  profile=.claude/.claude.json
  export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
  export CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1
fi
refresh_stamp=""
max_age=$((7 * 24 * 3600))

refresh_due() {
  if [ "$mode" != host ]; then
    [ "$refresh" -eq 1 ]
    return
  fi
  local version now stamp_data last_version="" last_at=""
  version=$(cd "$HOME" && claude --version 2>/dev/null | cut -d' ' -f1) || return 1
  [ -n "$version" ] || return 1
  now=$(date +%s)
  if [ "$refresh" -eq 0 ]; then
    stamp_data=$("${state[@]}" read .claude/yolo-refresh) || exit 1
    read -r last_version last_at <<< "$stamp_data" || true
    # Bash arithmetic evaluates expressions. Accept only decimal timestamps.
    if [[ "$last_version" = "$version" && "$last_at" =~ ^[0-9]{1,10}$ ]]; then
      last_at=$((10#$last_at))
      (( last_at <= now && now - last_at < max_age )) && return 1
    fi
  fi
  refresh_stamp="$version $now"
}

# The refresh skips project hooks and MCP servers: it only needs the
# startup fetch.
if [ "$online" -eq 0 ] && refresh_due; then
  echo "claude-yolo: refreshing the model list" >&2
  if env -u CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC \
    DISABLE_AUTOUPDATER=1 "$timeout" 15 claude \
    -p /model --strict-mcp-config --settings '{"disableAllHooks":true}' >/dev/null 2>&1; then
    if [ -n "$refresh_stamp" ]; then
      printf '%s\n' "$refresh_stamp" | "${state[@]}" write .claude/yolo-refresh
    fi
  else
    echo "claude-yolo: model list refresh failed, using the cached list" >&2
  fi
fi

"${state[@]}" --skip-empty update "$profile" "$jq" --arg cwd "$PWD" \
  '.projects[$cwd].hasTrustDialogAccepted = true'
export IS_SANDBOX=1 CLAUBBIT=1
if [ "$online" -eq 1 ]; then
  unset CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
else
  export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
fi
exec claude --dangerously-skip-permissions "$@"
