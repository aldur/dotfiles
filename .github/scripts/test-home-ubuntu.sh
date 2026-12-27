#!/usr/bin/env bash
# Run only on an ephemeral Ubuntu runner or disposable VM: this creates an account
# and installs one AppArmor policy. It never disables user-namespace restrictions.
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true || ${DOTFILES_HOME_TEST_DISPOSABLE:-} == 1 ]] || {
  echo 'Run on GitHub Actions, or set DOTFILES_HOME_TEST_DISPOSABLE=1 in a disposable Ubuntu VM.' >&2
  exit 1
}
# shellcheck source=/dev/null
source /etc/os-release
[[ $ID == ubuntu && ($VERSION_ID == 24.04 || $VERSION_ID == 26.04) ]] || {
  echo "Expected Ubuntu 24.04 or 26.04; found $ID $VERSION_ID." >&2
  exit 1
}
system=${1:?expected Nix system}
: "${RUNNER_TEMP:?}" "${SIGNING_KEYS:?}"
work="$RUNNER_TEMP/home-manager-ci"
logs="$work/logs"
mkdir -p "$logs"
repo="$PWD"
nix_args=(--option pure-eval true --no-write-lock-file
  --override-input gh-signing-keys "file+file://$SIGNING_KEYS")

home_user=''
home_dir=''
home_uid=''
nix_bin=''
# Filled by Nix's shell-escaped configuration records below.
bwrap='' configured_system='' atuin_daemon='' expected_git_name='' expected_git_email=''
run_home() {
  sudo --user="$home_user" env -i HOME="$home_dir" USER="$home_user" LOGNAME="$home_user" \
    PATH="$home_dir/.nix-profile/bin:$nix_bin:/usr/bin:/bin" \
    TERM=xterm-256color LC_ALL=C.UTF-8 \
    XDG_RUNTIME_DIR="/run/user/$home_uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$home_uid/bus" \
    /bin/sh -c 'cd "$HOME" && exec "$@"' home-test "$@"
}

check_home() {
  run_home env EXPECTED_GIT_NAME="$expected_git_name" EXPECTED_GIT_EMAIL="$1" EXPECT_ATUIN_DAEMON="$atuin_daemon" \
    /bin/bash -s -- activation "${@:2}" <.github/scripts/check-home-ubuntu.sh
}

report() {
  result=$?
  trap - EXIT
  if [[ -n $home_uid ]]; then
    run_home /usr/bin/systemctl --user --no-pager --failed >"$logs/failed-services.txt" 2>&1 || true
    # The runner owns the logs; only reading the journal needs root.
    # shellcheck disable=SC2024
    sudo journalctl --no-pager "_UID=$home_uid" -n 300 >"$logs/user-journal.txt" 2>&1 || true
  fi
  # shellcheck disable=SC2024
  sudo journalctl -k --no-pager -n 200 >"$logs/kernel-journal.txt" 2>&1 || true
  if ((result != 0)); then
    tail -n 60 "$logs"/*.log 2>/dev/null || true
    tail -n 100 "$logs/user-journal.txt" 2>/dev/null || true
  fi
  exit "$result"
}
# A failed function can leave stdout in a log that tail reads.
exec 3>&1
trap 'report >&3' EXIT

# Resolve the native output through the same #home interface used by users.
echo 'Building the default home generation...'
generation=$(nix build --quiet ${RUNNER_DEBUG:+-v} "${nix_args[@]}" --no-link --print-out-paths "$repo#home")
activation="$generation/activate"
home_config="$repo#legacyPackages.$system.homeConfiguration"
nix eval "${nix_args[@]}" --raw "$home_config" \
  --apply "$(cat .github/scripts/check-home-ubuntu.nix)" >"$work/home.env"
# shellcheck source=/dev/null
source "$work/home.env"
[[ $configured_system == "$system" ]]
nix_bin=$(dirname "$(readlink -f "$(command -v nix)")")
# A pre-existing account would make this an unsafe and misleading test.
if id "$home_user" &>/dev/null; then
  echo "Refusing to modify existing account $home_user" >&2
  home_user=''
  exit 1
fi
# Runner images put runner-specific XDG paths in /etc/environment, which PAM
# and systemd's environment generator also apply to newly created users.
# Remove them before starting this disposable account's user manager.
# https://github.com/actions/runner-images/issues/14649
sudo sed -i -E '/^[[:space:]]*(XDG_CONFIG_HOME|XDG_RUNTIME_DIR)=/d' /etc/environment
sudo useradd --create-home --home-dir "$home_dir" --shell /bin/bash "$home_user"
home_uid=$(id -u "$home_user")
sudo loginctl enable-linger "$home_user"
sudo systemctl start "user@$home_uid.service"
run_home mkdir -p "$home_dir/.local/state/nix/profiles" "$home_dir/.config/fish"
run_home /bin/bash -euo pipefail <<'SH'
printf '# existing fish config\n' > "$HOME/.config/fish/config.fish"
printf 'keep me\n' > "$HOME/unmanaged-marker"
SH

# Collision protection must abort before changing existing files.
echo 'Checking file protection and repeated activation...'
if run_home "$activation" >"$logs/collision.log" 2>&1; then
  echo 'Activation unexpectedly overwrote an unmanaged configuration.' >&2
  exit 1
fi
grep -E 'would be clobbered|would clobber|Existing file' "$logs/collision.log"
run_home grep -Fx '# existing fish config' "$home_dir/.config/fish/config.fish"

# Opt into backup, then repeat activation to catch profile/service idempotence.
run_home env HOME_MANAGER_BACKUP_EXT=before-dotfiles "$activation" >"$logs/activation.log" 2>&1
run_home "$activation" >"$logs/reactivation.log" 2>&1
run_home grep -Fx '# existing fish config' "$home_dir/.config/fish/config.fish.before-dotfiles"
run_home grep -Fx 'keep me' "$home_dir/unmanaged-marker"
[[ $(run_home readlink -f "$home_dir/.local/state/nix/profiles/home-manager") == "$generation" ]]
echo 'Checking user tools and services...'
check_home "$expected_git_email" home >"$logs/home.log" 2>&1
run_home fish -ic 'type -q ta; and type -q tls'

# Ubuntu's scoped userns allowance for this exact Nix-store bwrap. Keep the
# global AppArmor policy active, unlike the separate nested-sandbox check job.
restriction_before=$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns)
bash base_hosts/home-manager/install-bwrap-policy.sh "$bwrap"
[[ $(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns) == "$restriction_before" ]]

# Exercise lib.mkHome customization and a second generation, including agents.
echo 'Building the customized home generation...'
custom_git_email=home-manager-ci@example.invalid
custom_options="{
  system = \"$system\";
  modules = [{
    identity.email = \"$custom_git_email\";
    programs.aldur.claude-code.enable = true;
    programs.aldur.codex.enable = true;
  }];
}"
custom_drv=$(nix eval "${nix_args[@]}" --raw "$repo#lib.mkHome" \
  --apply "mkHome: (mkHome $custom_options).activationPackage.drvPath")
custom=$(nix build --quiet ${RUNNER_DEBUG:+-v} --option pure-eval true --no-link --print-out-paths "$custom_drv^*")
# Keep coverage of Ubuntu's user-private-group umask even if runner defaults change.
# shellcheck disable=SC2016
run_home /bin/bash -ec 'umask 0002; exec "$1"' home-test "$custom/activate" >"$logs/custom-activation.log" 2>&1
[[ $(run_home readlink -f "$home_dir/.local/state/nix/profiles/home-manager") == "$custom" ]]
echo 'Checking the customized environment and sandbox...'
check_home "$custom_git_email" sandbox >"$logs/sandbox.log" 2>&1
run_home /bin/bash -euo pipefail <<'SH'
cd "$HOME/workspace"
agent-sandbox --profile codex -- codex --version
agent-sandbox --profile claude -- claude --version
SH

# The original generation must remain usable after a customized one.
run_home "$activation" >"$logs/rollback.log" 2>&1
[[ $(run_home readlink -f "$home_dir/.local/state/nix/profiles/home-manager") == "$generation" ]]
check_home "$expected_git_email" rollback
printf 'Ubuntu %s: activation, customization, services, sandbox and rollback passed.\n' "$system"
