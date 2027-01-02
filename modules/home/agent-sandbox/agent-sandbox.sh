#!/usr/bin/env bash
set -euo pipefail

# @describe Run a command with an explicit filesystem and socket allowlist
# @sandbox-options@
# @option --store-seed <DIR> Private Nix seed store (required for evaluations)
# @arg cmd~ Command to run inside the sandbox (required)

# @sandbox-configuration@

# Configuration and pinned tools are supplied by package.nix. Initialize
# arrays even when an option is absent, as in the other argc-based wrappers.
argc_profile=()
argc_allow_host=()
argc_workspace=$PWD
argc_ro=()
argc_rw=()
argc_env=()
argc_git_write=0
argc_no_syd=0
argc_kvm=0
argc_tun=0
argc_vsock=0
argc_gpu=0
argc_docker=0
argc_journal=0
argc_hide=()
argc_store_seed=""
unset argc_network
argc_cmd=()
eval "$(argc --argc-eval "$0" "$@")"

die() {
  printf '%s: %s\n' "$sandbox_name" "$*" >&2
  exit 1
}

[ "${#argc_cmd[@]}" -gt 0 ] || die "missing command; usage: $sandbox_name [--ro PATH] [--rw PATH] -- COMMAND..."
allow_docker=0
allow_journal=0
allow_outbound_network=1
host_args=()
agent_args=()
extra_read_only_paths=()
extra_read_write_paths=()
runtime_allowlist=()
dbus_talk=()
extra_environment_allowlist=()
network_mode=host
if [ "${#argc_profile[@]}" -eq 0 ]; then
  argc_profile=(default)
fi
for profile in "${argc_profile[@]}"; do
  select_profile "$profile"
  case "$profile_network:$network_mode" in
    private:* | internet:host) network_mode=$profile_network ;;
    host:* | internet:*) ;;
    *) die "unknown profile network mode: $profile_network" ;;
  esac
done
if [ "$private_store" = 1 ]; then
  [ -n "$argc_store_seed" ] || die "--store-seed is required"
  [ -d "$argc_store_seed/nix/store" ] && [ -f "$argc_store_seed/nix/var/nix/db/db.sqlite" ] ||
    die "invalid Nix seed store: $argc_store_seed"
elif [ -n "$argc_store_seed" ]; then
  die "--store-seed requires the evaluation sandbox"
fi
network_mode=${argc_network-$network_mode}
case "$network_mode" in
  private | internet | host) ;;
  *) die "--network must be private, internet or host: $network_mode" ;;
esac
for name in "${argc_allow_host[@]}"; do
  [ "$network_mode" != host ] && [ "$allow_outbound_network" = 1 ] ||
    die "--allow-host requires an isolated network with outbound access"
  [[ "$name" =~ $hostname_pattern ]] || die "invalid --allow-host name"
  host_args+=("--extra-host=$name")
done
workspace=$argc_workspace
extra_read_only_paths+=("${argc_ro[@]}")
extra_read_write_paths+=("${argc_rw[@]}")
extra_environment_allowlist+=("${argc_env[@]}")
set -- "${argc_cmd[@]}"

# Device mounts need --dev-bind; ordinary grants are mounted with nodev.
device_mounts=()
add_device() {
  local flag=$1 device=$2 fd
  [ -c "$device" ] || die "$flag requires a host $device character device"
  [ -r "$device" ] && [ -w "$device" ] || die "$flag requires read and write access to $device"
  # Open the device to fail fast when a static node has no loaded driver.
  { exec {fd}<>"$device"; } 2>/dev/null || die "$flag cannot open $device"
  exec {fd}>&-
  device_mounts+=(--dev-bind "$device" "$device")
}

if [ "$argc_kvm" = 1 ]; then
  add_device --kvm /dev/kvm
fi
if [ "$argc_tun" = 1 ]; then
  add_device --tun /dev/net/tun
fi
if [ "$argc_vsock" = 1 ]; then
  add_device --vsock /dev/vhost-vsock
fi
if [ "$argc_gpu" = 1 ]; then
  render=/dev/dri/renderD128
  add_device --gpu "$render"
  # libdrm identifies the GPU by the major and minor numbers of the render node.
  extra_read_only_paths+=(
    "/sys/dev/char/$(stat -Lc '%Hr:%Lr' "$render")/device"
    /run/opengl-driver/share/vulkan/icd.d
  )
fi

# Bubblewrap preserves unrelated inherited descriptors. Close them in an
# already-parsed subshell before exec, including Bash's script descriptor.
# Only interactive/piped stdio crosses the boundary.
close_extra_fds() {
  local descriptor path
  [ -d /proc/self/fd ] || die "cannot enumerate inherited file descriptors"
  for path in /proc/self/fd/*; do
    descriptor=${path##*/}
    case "$descriptor" in
      0 | 1 | 2) continue ;;
    esac
    exec {descriptor}>&-
  done
}

uid=$EUID
username=$(id -un)
host_runtime=${XDG_RUNTIME_DIR:-/run/user/$uid}
runtime=/run/user/$uid
home_dir=$HOME
if [[ $home_dir != /* || $home_dir/ == *//* || $home_dir/ == */./* || $home_dir/ == */../* || $home_dir == *$'\n' ]]; then
  home_dir=$(realpath -ms -- "$HOME")
fi

# Expand only a leading ~/, never evaluate shell code from a path option.
expand_path() {
  local -n value=$1
  case "$value" in
    '~') value=$home_dir ;;
    '~/'*) value="$home_dir/${value:2}" ;;
  esac
  # Most built-in paths are already absolute and normalized.
  if [[ $value != /* || $value/ == *//* || $value/ == */./* || $value/ == */../* || $value == *$'\n' ]]; then
    value=$(realpath -ms -- "$value")
  fi
}

expand_path workspace
[ -d "$workspace" ] || die "workspace must be a directory: $workspace"

policy_args=(--writable "$workspace")
add_mount() {
  local mode=$1 path=$2 optional=${3:-0}
  expand_path path
  if [ ! -e "$path" ]; then
    [ "$optional" = 1 ] || die "path does not exist: $path"
    return
  fi
  policy_args+=("$mode" "$path")
}

if [ "$private_store" = 0 ]; then
  system_read_only_paths+=("/etc/profiles/per-user/$username")
fi
for path in "${system_read_only_paths[@]}"; do
  add_mount --system "$path" 1
done
for path in "${extra_read_write_paths[@]}"; do
  add_mount --writable "$path"
done

# Read-only grants are applied after writable ones. Keep installations out
# of writable agent state, and let explicit --ro grants restrict a workspace.
if [ "$allow_journal" = 1 ] || [ "$argc_journal" = 1 ]; then
  user_read_only_paths+=(/etc/machine-id /var/log/journal /run/log/journal)
fi
for path in "${user_read_only_paths[@]}"; do
  add_mount --readonly "$path" 1
done
for path in "${extra_read_only_paths[@]}"; do
  add_mount --readonly "$path"
done

# Runtime mounts grant access to services, regardless of mount writability.
# Reject absolute paths, parent traversal and the unfiltered session bus.
service_mounts=()
service_environment=()
for entry in "${runtime_allowlist[@]}"; do
  case "/$entry/" in
    //* | */../* | */./* | /bus/*) die "invalid runtime allowlist entry: $entry" ;;
  esac
  if [ -e "$host_runtime/$entry" ]; then
    source=$(realpath -e -- "$host_runtime/$entry")
    service_mounts+=(--bind "$source" "$runtime/$entry")
  fi
done

docker_args=()
if [ "$allow_docker" = 1 ] || [ "$argc_docker" = 1 ]; then
  [ -z "${DOCKER_CONTEXT:-}" ] || die "Docker contexts are not supported; unset DOCKER_CONTEXT and set DOCKER_HOST to a local Unix socket"
  if [ -n "${DOCKER_HOST:-}" ]; then
    case "$DOCKER_HOST" in
      unix:///*) docker_socket=${DOCKER_HOST#unix://} ;;
      *) die "Docker access requires a local Unix socket: set DOCKER_HOST=unix:///path/to/docker.sock" ;;
    esac
  else
    docker_socket=$host_runtime/docker.sock
  fi
  [ -S "$docker_socket" ] || die "Docker socket not found: $docker_socket; start Docker or set DOCKER_HOST"
  [ -w "$docker_socket" ] || die "Docker socket is not writable: $docker_socket"
  docker_socket=$(realpath -e -- "$docker_socket")
  # The Python launcher checks the daemon before mounting the socket.
  docker_args=(--docker-socket "$docker_socket")
  service_mounts+=(--sandbox-docker)
  service_environment+=(
    --setenv DOCKER_HOST "unix://$runtime/docker.sock"
    --unsetenv DOCKER_CONTEXT
  )
fi

cleanup() {
  if [ -n "${proxy_pid:-}" ]; then
    exec {proxy_fd}<&-
    wait "$proxy_pid" || true
  fi
  # Start cleanup outside the network supervisor. It reaps all descendants.
  local stores=("/tmp/agent-sandbox-reservations-$uid"/store-scratch-*)
  if [ -d "${stores[0]:-}" ]; then
    (
      close_extra_fds
      exec "$sandbox_python" -I -S "$sandbox_launcher" --clean-stores
    ) </dev/null >/dev/null 2>&1 &
  fi
}
proxy_pid=
trap cleanup EXIT

# The proxy runs outside the sandbox and exports only the filtered socket.
if (( ${#dbus_talk[@]} )); then
  bus_addr=${DBUS_SESSION_BUS_ADDRESS:-unix:path=$host_runtime/bus}
  proxy_dir=$(mktemp -d "/tmp/$sandbox_name-dbus-proxy.XXXXXX")
  proxy_sock=$proxy_dir/bus
  proxy_args=(--filter --talk=org.freedesktop.DBus)
  for bus in "${dbus_talk[@]}"; do
    proxy_args+=("--talk=$bus")
  done
  # The proxy signals readiness on this pipe and exits when the reader closes.
  exec {proxy_fd}< <(
    # A terminal hangup must not interrupt removal of the socket directory.
    trap '' HUP
    close_extra_fds
    # Keep cleanup with the proxy if the launcher receives SIGKILL.
    trap 'rm -rf -- "$proxy_dir"' EXIT
    xdg-dbus-proxy --fd=1 "$bus_addr" "$proxy_sock" "${proxy_args[@]}"
  )
  proxy_pid=$!
  read -r -N 1 -t 1 -u "$proxy_fd" || die "xdg-dbus-proxy did not come up"
  service_mounts+=(--bind "$proxy_sock" "$runtime/bus")
  service_environment+=(--setenv DBUS_SESSION_BUS_ADDRESS "unix:path=$runtime/bus")
fi

# Start empty. No host root, home, /persist, /tmp or /run bind is inherited.
filesystem_args=(
  --tmpfs /
  --dev /dev
  --proc /proc
  --sandbox-scratch
  --perms 0700 --dir "$home_dir/.gnupg"
  --dir "$runtime"
  --symlink "$sandbox_shell" /bin/sh
  --symlink "$sandbox_shell" /bin/bash
  --symlink "$sandbox_env" /usr/bin/env
)

store_args=()
if [ "$private_store" = 1 ] || [ -f /nix/var/nix/db/db.sqlite ]; then
  [ -n "$sandbox_nix" ] || die "this sandbox cannot manage a Nix store"
  filesystem_args+=(--sandbox-store)
  service_environment+=(--setenv NIX_REMOTE unix:///run/agent-nix.sock)
  store_args=(--store-shell "$sandbox_shell" --nix "$sandbox_nix")
  if [ "$argc_kvm" = 1 ]; then
    store_args+=(--kvm)
  fi
  if [ "$private_store" = 1 ]; then
    store_args+=(--store-seed "$argc_store_seed")
  fi
else
  filesystem_args+=(--ro-bind /nix/store /nix/store)
fi

# Inherit only the tools, editor, terminal and locale settings needed for ordinary
# command execution. Secrets, desktop endpoints and language/shell injection
# settings require an explicit --env NAME or a profile grant.
# Keep the inert pane ID so Codex enables its tmux resize recovery monitor.
# TMUX (the socket address) stays excluded; the host socket is not mounted.
environment_allowlist=(
  PATH EDITOR VISUAL TERM COLORTERM TERMINFO TERMINFO_DIRS TMUX_PANE LANG LANGUAGE
  LC_ALL LC_ADDRESS LC_COLLATE LC_CTYPE LC_IDENTIFICATION LC_MEASUREMENT
  LC_MESSAGES LC_MONETARY LC_NAME LC_NUMERIC LC_PAPER LC_TELEPHONE LC_TIME TZ
  LOCALE_ARCHIVE NIX_LD NIX_LD_LIBRARY_PATH NIX_SSL_CERT_FILE
  SSL_CERT_FILE SSL_CERT_DIR
)
environment_args=(--clearenv)
for name in "${environment_allowlist[@]}" "${extra_environment_allowlist[@]}"; do
  [[ "$name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || die "invalid environment variable name: $name"
  if [ "$argc_no_syd" = 0 ] && [[ "$name" = SYD_* || "$name" = LD_* ]]; then
    die "cannot pass $name to the Syd supervisor"
  fi
  [[ "$name" != DBUS_SESSION_BUS_ADDRESS ]] || continue
  if [[ -v "$name" ]]; then
    environment_args+=(--setenv "$name" "${!name}")
  fi
done
# These sandbox locations take precedence even over explicit env grants.
environment_args+=(
  --setenv HOME "$home_dir"
  --setenv USER "$username"
  --setenv LOGNAME "$username"
  --setenv SHELL "$sandbox_shell"
  --setenv TMPDIR /tmp
  --setenv TMP /tmp
  --setenv TEMP /tmp
  --setenv XDG_RUNTIME_DIR "$runtime"
  --setenv XDG_CONFIG_HOME "$home_dir/.config"
  --setenv XDG_CACHE_HOME "$home_dir/.cache"
  --setenv XDG_DATA_HOME "$home_dir/.local/share"
  --setenv XDG_STATE_HOME "$home_dir/.local/state"
  --setenv TMUX_TMPDIR /dev/null
  --setenv GNUPGHOME "$home_dir/.gnupg"
  --setenv GIT_DISCOVERY_ACROSS_FILESYSTEM 1
  "${service_environment[@]}"
)

if [[ -n "$sandbox_git_config" ]]; then
  environment_args+=(--setenv GIT_CONFIG_SYSTEM "$sandbox_git_config")
fi

isolation_args=(
  --die-with-parent
  --unshare-user --unshare-pid --unshare-ipc --unshare-uts --cap-drop ALL
  --seccomp 3
)

if [ "$argc_no_syd" = 0 ]; then
  [ "$argc_git_write" = 0 ] || die "--git-write requires --no-syd"
  # Yama requires this in the private user namespace. Syd drops it for the client.
  isolation_args+=(--cap-add CAP_SYS_PTRACE)
  policy_args+=(--syd)
  environment_args+=(--setenv GIT_OPTIONAL_LOCKS 0)
  # Keep the filtered environment and TMPDIR. Node and Bun use JIT.
  # Claude uses a non-PIE binary and project names that start with '-'.
  syd_args=(
    # Tests can repeatedly stop the same executable with SIGKILL.
    -msegvguard/expiry:0
    -mtrace/allow_unsafe_env:1 -mtrace/allow_unsafe_exec_libc:1
    -mtrace/allow_unsafe_exec_memory:1 -mtrace/allow_unsafe_exec_nopie:1
    -mtrace/allow_unsafe_filename:1 -mtrace/allow_unsafe_nice:1
    -mtrace/allow_unsafe_proc_pid_status:1
  )
  if [ "${HOSTTYPE:-}" = aarch64 ]; then
    # Nixpkgs libraries are not built with -mexecute-only, so XOM faults on aarch64.
    syd_args+=(-mtrace/allow_unsafe_noxom:1)
  fi
  if [ "$network_mode" != host ]; then
    syd_args+=(-mtrace/allow_unsafe_any_addr:1)
  fi
  if [ "$allow_journal" = 1 ] || [ "$argc_journal" = 1 ]; then
    syd_args+=(-mtrace/allow_unsafe_machine_id:1)
  fi
  if [ "$argc_kvm" = 1 ]; then
    # virtiofsd raises RLIMIT_NOFILE to the hard limit during VM startup.
    syd_args+=(-mtrace/allow_unsafe_prlimit:1)
  fi
  if [ "$argc_vsock" = 1 ]; then
    syd_args+=(-mtrace/allow_unsupp_socket:1)
  fi
  set -- "$sandbox_syd" -poff --sandbox-filters "${syd_args[@]}" -mlock:on -- "$@"
else
  printf '%s\n' 'agent-sandbox: WARNING: --no-syd permits new nested Git repositories and agent settings.' >&2
fi

# Hidden paths are mounted empty. The launcher mounts them last, after its
# own protection mounts, so that no other mount shows them again.
hide_args=(--empty-file "$sandbox_empty_file")
for path in "${argc_hide[@]}"; do
  expand_path path
  [ -e "$path" ] || die "path does not exist: $path"
  hide_args+=(--hide "$path")
done

# The network helper keeps the launcher UID and PID namespace unchanged.
network_prefix=()
if [ "$network_mode" != host ] && [ "$allow_outbound_network" = 0 ]; then
  isolation_args+=(--unshare-net)
elif [ "$network_mode" != host ]; then
  [ -c /dev/net/tun ] || die "private networking requires /dev/net/tun"
  # pasta leaves a process behind when it cannot open the device: test first.
  # Opening the device without configuring it changes nothing.
  { exec {tun}<>/dev/net/tun; } 2>/dev/null || die "private networking cannot open /dev/net/tun"
  exec {tun}>&-
  # The supervisor stops pasta and its children when this wrapper exits.
  network_prefix=(
    "$sandbox_python" -I -S "$sandbox_network" --pasta "$sandbox_pasta"
    --nft "$sandbox_nft" "${host_args[@]}"
    --bwrap "$sandbox_bwrap" --seccomp "$seccomp_filter"
  )
  if [ "$network_mode" = internet ]; then
    network_prefix+=(--internet)
  fi
  if (( ${#store_args[@]} )); then
    network_prefix+=(--overlay-launcher "$sandbox_launcher")
    if [ "$private_store" = 1 ]; then
      network_prefix+=(--store-seed "$argc_store_seed")
    fi
  fi
  network_prefix+=(--)
fi

launch=(
  "$sandbox_python" -I -S "$sandbox_launcher"
  --home "$home_dir" --git-write "$argc_git_write" "${agent_args[@]}"
  "${store_args[@]}"
  "${hide_args[@]}"
  "${docker_args[@]}"
  "${policy_args[@]}" -- "$sandbox_bwrap"
  "${filesystem_args[@]}"
  "${device_mounts[@]}"
  --sandbox-system
  --sandbox-writable
  "${service_mounts[@]}"
  "${environment_args[@]}"
  "${isolation_args[@]}"
  --chdir "$workspace" -- "$@"
)

# Keep the wrapper alive so its EXIT trap cleans up the proxy. The network
# helper opens the seccomp filter after namespace setup.
(
  close_extra_fds
  if [ "${#network_prefix[@]}" -gt 0 ]; then
    exec "${network_prefix[@]}" "${launch[@]}"
  fi
  exec "${launch[@]}" 3< "$seccomp_filter"
)
