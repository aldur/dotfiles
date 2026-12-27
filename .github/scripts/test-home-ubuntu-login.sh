#!/usr/bin/env bash
# Invoked through SSH after reboot, inheriting the managed login shell's environment.
set -euo pipefail
trap 'echo "Login check failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ $(id -un) == ubuntu && $HOME == /home/ubuntu ]]
[[ $XDG_RUNTIME_DIR == /run/user/$(id -u) ]]
[[ $EDITOR == nvim ]]
grep -qxF '# pre-existing config' "$HOME/.config/fish/config.fish.before-dotfiles"
grep -qxF preserved "$HOME/unmanaged-marker"
scripts="$HOME/dotfiles/.github/scripts"
config="path:$HOME/.config/home-manager#homeConfigurations.default"
settings=$(mktemp)
bwrap='' home_user='' home_dir='' expected_git_name='' expected_git_email='' atuin_daemon=''
nix eval --option pure-eval true --raw "$config" --apply "$(cat "$scripts/check-home-ubuntu.nix")" >"$settings"
# shellcheck source=/dev/null
source "$settings"
rm "$settings"
[[ $home_user == ubuntu && $home_dir == "$HOME" ]]
export EXPECTED_GIT_NAME="$expected_git_name" EXPECTED_GIT_EMAIL="$expected_git_email" EXPECT_ATUIN_DAEMON="$atuin_daemon"
bash "$scripts/check-home-ubuntu.sh" login home

[[ $(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns) == 1 ]]
# Check that the AppArmor policy permits the configured Bubblewrap after reboot.
"$bwrap" --unshare-user --ro-bind / / -- /usr/bin/true
mkdir -p "$HOME/workspace"
cd "$HOME/workspace"
git init signed-commit
cd signed-commit
# Use the disposable login key with the managed signing command.
export GIT_CONFIG_GLOBAL="$PWD/test.gitconfig"
git config --global include.path "$HOME/.config/git/config"
: >allowed-signers
git config --global gpg.ssh.allowedSignersFile "$PWD/allowed-signers"
if git commit --allow-empty -m 'Unlisted key'; then
  exit 1
fi
ssh-add -L | sed 's/^/test@example.invalid namespaces="git" /' >allowed-signers
git commit --allow-empty -m 'Test signing after SSH reconnect'
git verify-commit HEAD
test -z "$(systemctl --user --failed --no-legend)"
