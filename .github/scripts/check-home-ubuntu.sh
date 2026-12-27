#!/usr/bin/env bash
# Run as the managed user after activation or SSH login.
set -eEuo pipefail
trap 'echo "Home check failed at line $LINENO: $BASH_COMMAND" >&2' ERR

wait_home_unit() {
  local unit=$1 state deadline=$((SECONDS + 60))
  while true; do
    state=$(systemctl --user show "$unit" --property=ActiveState --value)
    case "$state" in
    active) return 0 ;;
    failed) break ;;
    esac
    ((SECONDS < deadline)) || break
    sleep 1
  done
  echo "$unit did not become active (last state: $state)." >&2
  systemctl --user --no-pager --full status "$unit" >&2 || true
  return 1
}

check_services() {
  wait_home_unit gpg-agent.socket
  if [[ ${EXPECT_ATUIN_DAEMON:?} == yes ]]; then
    wait_home_unit atuin-daemon.service
  fi
}

check_home() {
  systemd-run --user --wait --pipe --collect --setenv="EXPECTED_HOME=$HOME" /bin/sh -eu <<'SH'
test "$HOME" = "$EXPECTED_HOME"
test "${XDG_CONFIG_HOME:-$HOME/.config}" = "$HOME/.config"
test "$XDG_RUNTIME_DIR" = "/run/user/$(id -u)"
SH
  local tool
  for tool in nix fish git tmux lazyvim rg jq direnv totp-cli age ctags watch rga tree rig difft; do
    command -v "$tool"
  done
  test "$(git config --global user.name)" = "${EXPECTED_GIT_NAME:?}"
  tmux -L home-ci new-session -d -s smoke
  tmux -L home-ci show-options -gv prefix | grep -Fx C-a
  tmux -L home-ci kill-server
  lazyvim --headless '+qa!'
  check_services
  gpg-connect-agent /bye
  export ATUIN_SESSION
  ATUIN_SESSION=$(timeout 30s atuin uuid)
  local entry
  entry=$(timeout 30s atuin history start -- 'home-manager-ci')
  test -n "$entry"
  timeout 30s atuin history end --exit 0 "$entry"
}

check_sandbox() {
  mkdir -p "$HOME/workspace"
  cd "$HOME/workspace"
  printf 'workspace data\n' >visible
  agent-sandbox -- bash -euo pipefail <<'SANDBOX'
test -r visible
test ! -e "$HOME/unmanaged-marker"
printf 'sandbox write\n' >written
python3 -c 'import socket; assert socket.getaddrinfo("localhost", 443)'
SANDBOX
  grep -Fx 'sandbox write' written
}

# SSH already supplies the login environment in the VM.
if [[ ${1:?} == activation ]]; then
  set +u
  # shellcheck source=/dev/null
  source "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"
  set -u
fi
test "$(git config --global user.email)" = "${EXPECTED_GIT_EMAIL:?}"
case "$2" in
home) check_home ;;
rollback) check_services ;;
sandbox) check_sandbox ;;
*) exit 2 ;;
esac
