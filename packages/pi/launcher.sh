if [ "${1-}" = browser-prefetch ]; then
  if [[ -z "$browser" ]]; then
    echo 'Browser support is disabled in this Pi package.' >&2
    exit 1
  fi
  shift
  export PLAYWRIGHT_BROWSER_STATE_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/browser"
  exec "$browser" "$@"
fi

# The anonymous install/update ping (enableInstallTelemetry) defaults to
# on; PI_TELEMETRY=0 turns it off, along with provider attribution
# headers (docs/usage.md). Analytics (enableAnalytics) is already opt-in.
# Assigned as a default so the runtime override stays available.
export PI_TELEMETRY="${PI_TELEMETRY-0}"

# Pi requires the subcommand first and rejects plugin flags after it.
skip_version_check=1
case "${1-}" in
auth) flags=() ;;
install | remove | uninstall | update | list | config | mcp)
  flags=()
  skip_version_check=
  ;;
esac

# pi never installs an update on its own, but every start pings
# pi.dev/api/latest-version and nags about newer releases. Turned off, so
# updates only ever happen when `pi update` is run — which resolves the
# release to install through that same check, hence the exception above.
export PI_SKIP_VERSION_CHECK="${PI_SKIP_VERSION_CHECK-$skip_version_check}"

run_pi() {
  local pi_bin="$1"
  shift
  # Add local server settings after Pi's own help.
  if [[ $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
    "$pi_bin" "${flags[@]}" "$@"
    printf '%s\n' "$help_sections"
    exit 0
  fi
  exec "$pi_bin" "${flags[@]}" "$@"
}
