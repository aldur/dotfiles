use_pnpm() {
  export PNPM_HOME="$pnpm_home"
  export PATH="$pnpm_home/bin:$pnpm_home:$pnpm_tools:$PATH"
}

# If the user directory contains a Pi installation, use it.
# pnpm 11 puts the commands in $PNPM_HOME/bin. Versions before pnpm 11 use $PNPM_HOME.
for user_pi in "$pnpm_home/bin/pi" "$pnpm_home/pi"; do
  if [ -x "$user_pi" ]; then
    use_pnpm
    run_pi "$user_pi" "$@"
  fi
done

# The Nix store copy cannot update itself. Install Pi in the user directory.
# The loop above selects this installation when Pi starts again.
if [ "${1-}" = update ]; then
  use_pnpm
  exec pnpm install -g \
    --ignore-scripts --config.minimumReleaseAge=0 "$npm_package"
fi
