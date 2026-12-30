logdir=/var/log/entrypoint
mkdir -p "$logdir"
fail() {
  local msg=$1
  shift
  printf '\033[1;31mentrypoint: %s\033[0m\n' "$msg"
  for log; do
    printf '\033[1;31mentrypoint: last lines of %s\033[0m\n' "$log"
    tail -n 30 "$log" 2>/dev/null || true
  done
  exit 1
}
trap 'fail "command failed at line $LINENO: $BASH_COMMAND"' ERR

mkdir -p /nix/var/nix/daemon-socket
# Detach the daemon from the controlling terminal.
setsid "$nix_package"/bin/nix-daemon \
  </dev/null >"$logdir/nix-daemon.log" 2>&1 &
for _ in $(seq 1 200); do
  [ -S /nix/var/nix/daemon-socket/socket ] && break
  sleep 0.05
done
[ -S /nix/var/nix/daemon-socket/socket ] \
  || fail "nix-daemon socket missing after 10s" "$logdir/nix-daemon.log"

ln -sfn "$toplevel" /run/current-system
"$toplevel"/activate >"$logdir/system-activation.log" 2>&1 \
  || fail "system activation failed" "$logdir/system-activation.log"

if [[ -n "$hm_activate" ]]; then
  runuser -u "$username" -- "$mkdir" -p "/home/$username/.local/state/nix/profiles"
  {
    runuser -u "$username" -- "$nix_package"/bin/nix-store -q --hash "$hm_activate" \
      && runuser -u "$username" -- "$nix_package"/bin/nix-store --realise "$hm_activate" \
        --add-root /tmp/.hm-preflight-root
  } >"$logdir/nix-preflight.log" 2>&1 \
    || fail "nix daemon preflight failed (home-manager activation would too)" \
      "$logdir/nix-preflight.log" "$logdir/nix-daemon.log"
  runuser -u "$username" -- "$hm_activate"/activate --driver-version 1 \
    >"$logdir/home-manager.log" 2>&1 \
    || fail "home-manager activation failed" "$logdir/home-manager.log"
fi

# Provide the runtime dir a logind session (or lingering) would create, so
# agent sockets land where tools expect them.
mkdir -p "/run/user/$uid"
chown "$username":users "/run/user/$uid"
chmod 700 "/run/user/$uid"

# `container run --ssh` forwards the host's SSH agent socket to
# /var/host-services/ssh-auth.sock, created root:root by the runtime.
if [ -S "${SSH_AUTH_SOCK:-}" ]; then
  chown "$username":users "$SSH_AUTH_SOCK"
fi

if [ "${CONTAINER_DEBUG:-}" = 1 ]; then
  echo "== entrypoint debug =="
  [ -t 0 ] && echo "fd0 is a tty: yes" || echo "fd0 is a tty: no"
  (: >/dev/tty) 2>/dev/null && echo "PID1 has a ctty: yes" || echo "PID1 has a ctty: no"
  echo "fd0 -> $(readlink /proc/$$/fd/0 2>/dev/null)"
  echo "PID1 tty_nr: $(cut -d' ' -f7 /proc/1/stat 2>/dev/null)"
fi

cd "/home/$username"
# Hand off to the user's shell. Both Apple `container` (vmexec's childSetup
# does setsid() + ioctl(TIOCSCTTY) before exec'ing us — see
# containerization vminitd/Sources/vmexec/RunCommand.swift) and podman give
# PID 1 the pty as a *controlling* terminal, so plain `runuser` (no new
# session) inherits it and the shell gets job control. The `setsid -c`
# branch is a safety net for a runtime that hands us a tty without
# claiming it; unlike `runuser --pty` it adds no I/O proxy that an
# activation orphan's death could wedge.
# Non-interactive `container run <img> <cmd>` (no tty) just runs <cmd>.
if [ -t 0 ] && ! (: >/dev/tty) 2>/dev/null; then
  exec setsid -c -w runuser -u "$username" -- "$@"
else
  exec runuser -u "$username" -- "$@"
fi
