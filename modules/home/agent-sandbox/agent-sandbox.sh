#!/usr/bin/env bash
set -euo pipefail

# @describe Run a command with an explicit filesystem and socket allowlist
# @option --profile <NAME> Mount profile (default: generic tools, no agent state)
# @option --workspace <DIR> Writable workspace (default: launch directory)
# @option --ro* <PATH> Additional existing read-only file or directory
# @option --rw* <PATH> Additional existing writable file or directory
# @option --env* <NAME> Additional inherited environment variable (repeatable)
# @flag --git-write Allow Git metadata writes for this launch (including hooks/config)
# @flag --kvm Forward /dev/kvm for hardware-accelerated virtual machines
# @flag --tun Forward /dev/net/tun for nested private networks
# @flag --vsock Forward /dev/vhost-vsock for VM communication
# @flag --gpu Forward /dev/dri/renderD128 and Vulkan driver manifests
# @flag --docker Allow access to the current user's rootless Docker daemon
# @flag --journal Allow read-only access to the host systemd journal
# @option --hide* <PATH> Existing file or directory to show empty (repeatable)
# @option --store-seed <DIR> Private Nix seed store (required for evaluations)
# @option --network <MODE> Network mode: private or host (default: profile setting)
# @arg cmd~ Command to run inside the sandbox (required)

# @sandbox-configuration@

# Configuration and pinned tools are supplied by package.nix. Initialize
# arrays even when an option is absent, as in the other argc-based wrappers.
argc_profile=default
argc_workspace=$PWD
argc_ro=()
argc_rw=()
argc_env=()
argc_git_write=0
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
select_profile "$argc_profile"
if [ "$private_store" = 1 ]; then
  [ -n "$argc_store_seed" ] || die "--store-seed is required"
  [ -d "$argc_store_seed/nix/store" ] && [ -f "$argc_store_seed/nix/var/nix/db/db.sqlite" ] ||
    die "invalid Nix seed store: $argc_store_seed"
  allow_nix_daemon=0
elif [ -n "$argc_store_seed" ]; then
  die "--store-seed requires the evaluation sandbox"
fi
network_mode=${argc_network-$network_mode}
case "$network_mode" in
  private | host) ;;
  *) die "--network must be private or host: $network_mode" ;;
esac
workspace=$argc_workspace
extra_read_only_paths+=("${argc_ro[@]}")
extra_read_write_paths+=("${argc_rw[@]}")
extra_environment_allowlist+=("${argc_env[@]}")
set -- "${argc_cmd[@]}"

# Device mounts need --dev-bind; ordinary grants are mounted with nodev.
device_mounts=()
add_device() {
  local flag=$1 device=$2
  [ -c "$device" ] || die "$flag requires a host $device character device"
  [ -r "$device" ] && [ -w "$device" ] || die "$flag requires read and write access to $device"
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

uid=$(id -u)
username=$(id -un)
host_runtime=${XDG_RUNTIME_DIR:-/run/user/$uid}
runtime=/run/user/$uid
home_dir=$(realpath -ms -- "$HOME")
home_source=$(realpath -e -- "$home_dir")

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

resolve_grant() {
  local path=$1 candidate
  local -n resolved=$2
  resolved=$(realpath -e -- "$path") || die "path does not exist: $path"
  # Check the resolved source too, so a symlink cannot turn a small grant
  # into the entire host or home. More specific paths can be added explicitly.
  for candidate in "$path" "$resolved"; do
    if [[ "$home_dir/" == "$candidate/"* || "$home_source/" == "$candidate/"* ]]; then
      die "refusing broad filesystem grant: $path"
    fi
    case "$candidate" in
      / | /home | "$home_dir" | /persist | /tmp | /var | /var/tmp | /run | /nix | /nix/store | /etc | /dev | /proc | /sys)
        die "refusing broad filesystem grant: $path" ;;
    esac
  done
}

expand_path workspace
workspace_source=
resolve_grant "$workspace" workspace_source
[ -d "$workspace" ] || die "workspace must be a directory: $workspace"

# Resolve sources on the host. Keep the requested destination paths.
# Optional built-ins may be absent; user-supplied grants must exist.
mount_args=()
add_mount() {
  local mode=$1 path=$2 optional=${3:-0} source
  expand_path path
  if [ "$optional" = 1 ] && [ ! -e "$path" ]; then
    return
  fi
  resolve_grant "$path" source
  mount_args+=("$mode" "$source" "$path")
}

# Mount only the system files selected by the package.
if [ "$private_store" = 0 ]; then
  system_read_only_paths+=("/etc/profiles/per-user/$username")
fi
for path in "${system_read_only_paths[@]}"; do
  case "$path" in
    /etc/passwd | /etc/group) add_mount --sandbox-account-file "$path" 1 ;;
    *) add_mount --ro-bind "$path" 1 ;;
  esac
done
system_mounts=("${mount_args[@]}")

# Writable grants: the workspace, existing state of the selected agent,
# and extra user grants. Everything else in the private home is ephemeral.
mount_args=(--bind "$workspace_source" "$workspace")
for path in "${agent_read_write_paths[@]}"; do
  add_mount --bind "$path" 1
done
for path in "${extra_read_write_paths[@]}"; do
  add_mount --bind "$path"
done
writable_mounts=("${mount_args[@]}")
mount_args=()

# Read-only grants are applied after writable ones. Keep installations out
# of writable agent state, and let explicit --ro grants restrict a workspace.
if [ "$allow_journal" = 1 ] || [ "$argc_journal" = 1 ]; then
  user_read_only_paths+=(/etc/machine-id /var/log/journal /run/log/journal)
fi
for path in "${user_read_only_paths[@]}" "${agent_read_only_paths[@]}"; do
  add_mount --ro-bind "$path" 1
done
for path in "${extra_read_only_paths[@]}"; do
  add_mount --ro-bind "$path"
done
read_only_mounts=("${mount_args[@]}")

# Runtime mounts grant access to services, regardless of mount writability.
# Reject absolute paths, parent traversal and the unfiltered session bus.
service_mounts=()
nix_environment=()
for entry in "${runtime_allowlist[@]}"; do
  case "/$entry/" in
    //* | */../* | */./* | /bus/*) die "invalid runtime allowlist entry: $entry" ;;
  esac
  if [ -e "$host_runtime/$entry" ]; then
    source=$(realpath -e -- "$host_runtime/$entry")
    service_mounts+=(--bind "$source" "$runtime/$entry")
  fi
done
if [ "$allow_nix_daemon" = 1 ] && [ -S /nix/var/nix/daemon-socket/socket ]; then
  service_mounts+=(
    --bind /nix/var/nix/daemon-socket/socket /nix/var/nix/daemon-socket/socket
  )
  nix_environment=(--setenv NIX_REMOTE daemon)
fi

docker_environment=()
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
  docker_environment=(
    --setenv DOCKER_HOST "unix://$runtime/docker.sock"
    --unsetenv DOCKER_CONTEXT
  )
fi

# The proxy runs outside the sandbox and exports only the filtered socket.
if [ "$enable_dbus" = 1 ]; then
  bus_addr=${DBUS_SESSION_BUS_ADDRESS:-unix:path=$host_runtime/bus}
  proxy_dir=$(mktemp -d "/tmp/$sandbox_name-dbus-proxy.XXXXXX")
  proxy_sock=$proxy_dir/bus
  proxy_args=(--filter --talk=org.freedesktop.DBus)
  for bus in "${dbus_talk[@]}"; do
    proxy_args+=("--talk=$bus")
  done
  (
    close_extra_fds
    exec xdg-dbus-proxy "$bus_addr" "$proxy_sock" "${proxy_args[@]}"
  ) &
  proxy_pid=$!
  trap 'kill "$proxy_pid" 2>/dev/null || true; rm -rf -- "$proxy_dir"' EXIT
  delay=0.005
  for _ in {1..11}; do
    [ -S "$proxy_sock" ] && break
    sleep "$delay"
    delay=0.1
  done
  [ -S "$proxy_sock" ] || die "xdg-dbus-proxy did not come up"
  service_mounts+=(--bind "$proxy_sock" "$runtime/bus")
fi

# Start empty. No host root, home, /persist, /tmp or /run bind is inherited.
filesystem_args=(
  --tmpfs /
  --dev /dev
  --sandbox-scratch
  --perms 0700 --dir "$home_dir/.gnupg"
  --dir "$runtime"
  --symlink "$sandbox_shell" /bin/sh
  --symlink "$sandbox_shell" /bin/bash
  --symlink "$sandbox_env" /usr/bin/env
)

store_args=()
if [ "$private_store" = 1 ]; then
  filesystem_args+=(--sandbox-store)
  nix_environment=(--setenv NIX_REMOTE local)
  store_args=(--store-seed "$argc_store_seed" --store-shell "$sandbox_shell")
else
  filesystem_args+=(--ro-bind /nix/store /nix/store)
fi

if [ "$dangerously_inherit_proc" -eq 1 ]; then
  filesystem_args+=(--ro-bind /proc /proc)
else
  filesystem_args+=(--proc /proc)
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
  --setenv DBUS_SESSION_BUS_ADDRESS "unix:path=$runtime/bus"
  --setenv TMUX_TMPDIR /dev/null
  --setenv GNUPGHOME "$home_dir/.gnupg"
  --setenv GIT_DISCOVERY_ACROSS_FILESYSTEM 1
  "${nix_environment[@]}"
  "${docker_environment[@]}"
)

isolation_args=(
  --die-with-parent
  --unshare-user --unshare-pid --unshare-ipc --unshare-uts --cap-drop ALL
  --seccomp 3
)

# Hidden paths are mounted empty. The launcher mounts them last, after its
# own protection mounts, so that no other mount shows them again.
hide_args=(--empty-file "$sandbox_empty_file")
for path in "${argc_hide[@]}"; do
  expand_path path
  [ -e "$path" ] || die "path does not exist: $path"
  hide_args+=(--hide "$path")
done

# The network helper keeps the launcher UID and PID namespace unchanged.
# Only loopback and ports are private; outbound destinations are unrestricted.
network_prefix=()
if [ "$network_mode" = private ] && [ "$allow_outbound_network" = 0 ]; then
  isolation_args+=(--unshare-net)
elif [ "$network_mode" = private ]; then
  [ -c /dev/net/tun ] || die "private networking requires /dev/net/tun"
  # pasta leaves a process behind when it cannot open the device: test first.
  # Opening the device without configuring it changes nothing.
  { exec {tun}<>/dev/net/tun; } 2>/dev/null || die "private networking cannot open /dev/net/tun"
  exec {tun}>&-
  # The supervisor stops pasta and its children when this wrapper exits.
  network_prefix=(
    "$sandbox_python" -I "$sandbox_network" --pasta "$sandbox_pasta"
    --bwrap "$sandbox_bwrap" --seccomp "$seccomp_filter" --
  )
fi

policy_args=()
for ((index = 0; index < ${#writable_mounts[@]}; index += 3)); do
  policy_args+=(--writable "${writable_mounts[index + 1]}" "${writable_mounts[index + 2]}")
done
for ((index = 0; index < ${#read_only_mounts[@]}; index += 3)); do
  policy_args+=(--readonly "${read_only_mounts[index + 1]}" "${read_only_mounts[index + 2]}")
done

launch=(
  "$sandbox_python" -I "$sandbox_launcher"
  --home "$home_dir" --state-kind "$agent_state_kind" --git-write "$argc_git_write"
  "${store_args[@]}"
  "${hide_args[@]}"
  "${docker_args[@]}"
  "${policy_args[@]}" -- "$sandbox_bwrap"
  "${filesystem_args[@]}"
  "${device_mounts[@]}"
  "${system_mounts[@]}"
  --sandbox-writable
  --sandbox-state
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
