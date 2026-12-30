declare argc_dir argc_port argc_memory argc_cores argc_disk_size
declare argc_store_image argc_file
declare argc_verbose argc_clean argc_ephemeral argc_persistent argc_show_boot argc_gui
declare argc_clipboard argc_no_clipboard argc_no_sandbox argc_no_network
eval "$(argc --argc-eval "$0" "$@")"

# Some setup commands (notably readlink -f) fail without a diagnostic.
launcher_error() {
  local status=$1 line=$2
  printf 'VM launcher failed at line %s (exit status %s).\n' "$line" "$status" >&2
  exit "$status"
}
trap 'launcher_error "$?" "$LINENO"' ERR

# Validate and resolve files before --clean, disk creation, and sandbox
# setup. Reuse the canonical paths for fw_cfg and the macOS allowlist.
FILE_ARGS=()
FILE_PATHS=()
FILE_MESSAGES=()
for file_spec in "${argc_file[@]}"; do
  if [[ "$file_spec" =~ ^([A-Za-z0-9._-]+)=(.+)$ ]]; then
    file_name="${BASH_REMATCH[1]}"
    file_path="${BASH_REMATCH[2]}"
  else
    printf 'Invalid file specification: %s (want NAME=PATH)\n' "$file_spec" >&2
    exit 1
  fi
  if [[ ! -f "$file_path" || ! -r "$file_path" ]]; then
    printf 'Cannot read file: %s\n' "$file_path" >&2
    if [[ "$file_path" == \~/* ]]; then
      printf "Use --file \"NAME=\$HOME/path/to/file\"; the shell left ~ unexpanded.\n" >&2
    fi
    exit 1
  fi
  file_path=$(readlink -f "$file_path")
  FILE_PATHS+=("$file_path")
  FILE_ARGS+=(-fw_cfg "name=opt/qemu-vm/$file_name,file=$file_path")
  FILE_MESSAGES+=("  File: $file_path -> /run/qemu-vm-files/$file_name")
done

[[ "${argc_ephemeral:-0}" -eq 1 ]] && EPHEMERAL=1
[[ "${argc_persistent:-0}" -eq 1 ]] && EPHEMERAL=0
[[ "${argc_clipboard:-0}" -eq 1 ]] && CLIPBOARD=1
[[ "${argc_no_clipboard:-0}" -eq 1 ]] && CLIPBOARD=0
NETWORK=1
[[ "${argc_no_network:-0}" -eq 1 ]] && NETWORK=0
if [[ "$NETWORK" -eq 0 && -n "${argc_port:-}" ]]; then
  echo "--port needs a network; drop --no-network"
  exit 1
fi

VM_DIR="${argc_dir:-$DEFAULT_DIR}"
MEMORY="${argc_memory:-$DEFAULT_MEMORY}"
CORES="${argc_cores:-$DEFAULT_CORES}"
DISK_SIZE="${argc_disk_size:-$DEFAULT_DISK_SIZE}"
NIX_DISK_IMAGE="$VM_DIR/nixos.qcow2"
STORE_IMAGE="${argc_store_image:-$DEFAULT_STORE}"
# Canonical, like the disk image: the sandbox matches canonical paths.
STORE_IMAGE=$(readlink -f "$STORE_IMAGE")

umask 077
mkdir -p "$VM_DIR"

# Handle clean flag
if [[ "${argc_clean:-0}" -eq 1 ]]; then
  echo "Cleaning VM state in $VM_DIR..."
  rm -f "$NIX_DISK_IMAGE"
fi

# Create disk image if it doesn't exist
if [[ ! -f "$NIX_DISK_IMAGE" ]]; then
  echo "Creating VM disk: $NIX_DISK_IMAGE (${DISK_SIZE}G)"
  DISK_SIZE_MB=$((DISK_SIZE * 1024))
  TEMP_RAW=$(mktemp)
  qemu-img create -f raw "$TEMP_RAW" "${DISK_SIZE_MB}M"
  mkfs.ext4 -L nixos "$TEMP_RAW"
  qemu-img convert -p -f raw -O qcow2 "$TEMP_RAW" "$NIX_DISK_IMAGE"
  rm "$TEMP_RAW"
fi

chmod 600 "$NIX_DISK_IMAGE"
NIX_DISK_IMAGE=$(readlink -f "$NIX_DISK_IMAGE")

# The guest network. gvproxy serves DHCP on 192.168.127.0/24 and
# gives this MAC the fixed lease 192.168.127.2. The port forwards
# below point at that address.
GUEST_IP=192.168.127.2
GUEST_MAC=5a:94:ef:e4:0c:ee

# Port forwards, as `stack.forwards` entries of the gvproxy config,
# and the host ports that the gvproxy sandbox lets it bind.
FORWARDS=()
BIND_RULES=()
if [[ -n "${argc_port:-}" ]]; then
  # argc returns a repeated option as an array.
  for port_spec in "${argc_port[@]}"; do
    if [[ "$port_spec" =~ ^([0-9]+):([0-9]+)$ ]]; then
      guest_port="${BASH_REMATCH[1]}"
      host_port="${BASH_REMATCH[2]}"
    elif [[ "$port_spec" =~ ^([0-9]+)$ ]]; then
      guest_port="${BASH_REMATCH[1]}"
      host_port="$guest_port"
    else
      echo "Invalid port specification: $port_spec"
      exit 1
    fi

    FORWARDS+=("    127.0.0.1:$host_port: $GUEST_IP:$guest_port")
    BIND_RULES+=("(allow network-bind network-inbound (local ip \"localhost:$host_port\"))")

    if [[ "${argc_verbose:-0}" -eq 1 ]]; then
      echo "Forwarding: localhost:$host_port -> guest:$guest_port"
    fi
  done
fi

# Control boot message visibility
if [[ "${argc_show_boot:-0}" -eq 1 ]]; then
  EXTRA_KERNEL_PARAMS="ignore_loglevel loglevel=7 systemd.show_status=yes"
else
  EXTRA_KERNEL_PARAMS="quiet loglevel=0 systemd.show_status=no"
fi

# The run directory: the store image symlink, the sockets, the gvproxy
# config and log, and the sandbox profiles. Exported, so the
# temporary disk of `--ephemeral` lands here too.
# readlink -f: the sandbox profiles below match canonical paths, and
# macOS keeps the user temp dir under /var, a symlink to /private/var.
TMPDIR=$(readlink -f "$(mktemp -d nix-vm.XXXXXXXXXX --tmpdir)")
export TMPDIR
ln -s "$STORE_IMAGE" "$TMPDIR/store.img"

# gvproxy listens here for the QEMU stream netdev.
NET_SOCKET="$TMPDIR/net.sock"
MONITOR_SOCKET="$TMPDIR/monitor.sock"
GVPROXY_CONFIG="$TMPDIR/gvproxy.yaml"
GVPROXY_LOG="$TMPDIR/gvproxy.log"
# disable-guest-api and disable-host-nat come from
# overlays/overrides/gvproxy-guest-isolation.patch; denyHostAccess
# and loopbackForwardsOnly from gvproxy-host-isolation.patch. With
# them the guest reaches no address of the host, on any platform.
if [[ "$NETWORK" -eq 1 ]]; then
  {
    echo "log-level: $([[ "${argc_verbose:-0}" -eq 1 ]] && echo info || echo warning)"
    echo "log-file: $GVPROXY_LOG"
    echo "disable-guest-api: true"
    echo "disable-host-nat: true"
    echo "interfaces:"
    echo "  qemu: unix://$NET_SOCKET"
    echo "stack:"
    echo "  denyHostAccess: true"
    echo "  loopbackForwardsOnly: true"
    echo "  dhcpStaticLeases:"
    echo "    $GUEST_IP: $GUEST_MAC"
    echo "  forwards:"
    printf '%s\n' "${FORWARDS[@]}"
  } > "$GVPROXY_CONFIG"
fi

configure_sandbox

echo "Starting VM..."
echo "  Memory: ${MEMORY}MB"
echo "  Cores: $CORES"
echo "  Disk: $NIX_DISK_IMAGE"
if [[ "${argc_show_boot:-0}" -eq 1 ]]; then
  echo "  Boot output: visible"
else
  echo "  Boot output: hidden (use --show-boot to see)"
fi
if [[ "$NETWORK" -eq 1 ]]; then
  echo "  Network: gvproxy, guest $GUEST_IP"
else
  echo "  Network: none"
fi
echo "  Monitor: nc -U $MONITOR_SOCKET"
if [[ "$SANDBOX" -eq 1 ]]; then
  echo "  Sandbox: sandbox-exec (use --no-sandbox to disable)"
fi
if [[ "$EPHEMERAL" -eq 1 ]]; then
  echo "  Ephemeral mode: enabled"
fi
if [[ "${argc_gui:-0}" -eq 1 ]]; then
  echo "  Display: graphical window (serial console stays on this terminal)"
fi
if [[ "$CLIPBOARD" -eq 1 ]]; then
  echo "  Clipboard: shared"
fi

# The validated files are exposed through fw_cfg and copied by the
# guest module to /run/qemu-vm-files at boot.
for message in "${FILE_MESSAGES[@]}"; do echo "$message"; done
echo ""

# Build the QEMU command — no shell passthrough, all options are explicit.
# Each flag is commented for auditability.
QEMU_ARGS=(
  # -- Hardening --
  -nodefaults        # Suppress all default devices (serial, parallel, VGA, floppy, etc.)
  -no-user-config    # Skip loading QEMU config files from the host
  "${SECCOMP[@]}"

  # -- Machine --
  -name "$VM_NAME"
  -m "$MEMORY"       # Guest RAM
  -smp "$CORES"      # Guest CPU cores

  # -- Entropy --
  # Feed host entropy to the guest via virtio-rng
  -device virtio-rng-pci

  # -- Console --
  # The serial console is on this terminal. signal=off gives Ctrl-C
  # to the guest. The monitor runs host commands, so it is not on
  # the terminal: nothing the guest writes to the terminal can reach
  # it. Connect with `nc -U`.
  -chardev "stdio,id=console,signal=off"
  -serial chardev:console
  -monitor "unix:$MONITOR_SOCKET,server=on,wait=off"

  # -- Storage --
  # Root disk (qcow2, writable). The explicit format stops QEMU from
  # probing the image, which a guest could otherwise shape.
  -drive "cache=writeback,file=$NIX_DISK_IMAGE,format=qcow2,id=drive1,if=none,index=1,werror=report"
  -device "virtio-blk-pci,bootindex=1,drive=drive1,serial=root"
  # Nix store image (EROFS, readonly — guest uses overlayfs for writes)
  -drive "file=$TMPDIR/store.img,format=raw,readonly=on,id=drive2,if=none,index=2"
  -device "virtio-blk-pci,bootindex=2,drive=drive2"
)
add_boot_args

# -- Network --
# gvproxy does NAT, DHCP, DNS, and the port forwards in its own
# process, with the memory-safe stack of gVisor. QEMU only holds a
# unix socket to it, so it has no in-process SLiRP. `--no-network`
# leaves the guest without a NIC.
if [[ "$NETWORK" -eq 1 ]]; then
  QEMU_ARGS+=(
    -device "virtio-net-pci,netdev=net0,mac=$GUEST_MAC"
    -netdev "stream,id=net0,server=off,addr.type=unix,addr.path=$NET_SOCKET"
  )
fi

# -- Display --
# `-nodefaults` above gives the guest no GPU. `--gui` adds a virtio GPU,
# a keyboard, and an absolute pointer, and opens the native display of
# the host. Without it, the VM has only the serial console.
if [[ "${argc_gui:-0}" -eq 1 ]]; then
  QEMU_ARGS+=(
    -display "$DISPLAY_DRIVER"
    -device virtio-gpu-pci
    -device virtio-keyboard-pci
    -device virtio-tablet-pci
  )
else
  QEMU_ARGS+=(-display none)
fi

# -- Clipboard --
# QEMU speaks the vdagent protocol itself, so no SPICE is needed. The
# Cocoa display syncs its clipboard with the guest agent. The GTK
# display does not: nixpkgs builds QEMU without `gtk-clipboard`.
if [[ "$CLIPBOARD" -eq 1 ]]; then
  QEMU_ARGS+=(
    -device virtio-serial-pci
    -chardev "qemu-vdagent,id=vdagent,name=vdagent,clipboard=on"
    -device "virtserialport,chardev=vdagent,name=com.redhat.spice.0"
  )
fi

QEMU_ARGS+=("${FILE_ARGS[@]}")

# Snapshot mode: changes to drives are not persisted
if [[ "$EPHEMERAL" -eq 1 ]]; then
  QEMU_ARGS+=(-snapshot)
fi

if [[ "${argc_verbose:-0}" -eq 1 ]]; then
  echo "QEMU binary: ${QEMU[*]}"
  echo "QEMU args:"
  printf '  %s\n' "${QEMU_ARGS[@]}"
  if [[ "$NETWORK" -eq 1 ]]; then
    echo "gvproxy config: $GVPROXY_CONFIG"
    echo "gvproxy log: $GVPROXY_LOG"
  fi
  echo ""
fi

# gvproxy must listen before QEMU connects. QEMU runs as a child, not
# with exec, so the trap can stop gvproxy at exit.
# The log-file setting covers gvproxy's own logger only. Its TCP
# proxy logs dial errors to stderr, so send that to the file too and
# keep the terminal for the serial console.
GVPROXY_PID=""
# gvproxy exits by itself when QEMU closes the socket, so the kill
# may find nothing.
trap 'if [[ -n "$GVPROXY_PID" ]]; then kill "$GVPROXY_PID" 2>/dev/null || true; fi; rm -rf "$TMPDIR"' EXIT
if [[ "$NETWORK" -eq 1 ]]; then
  "${GVPROXY_WRAP[@]}" "$GVPROXY" -config "$GVPROXY_CONFIG" >>"$GVPROXY_LOG" 2>&1 &
  GVPROXY_PID=$!
  for _ in $(seq 50); do
    [[ -S "$NET_SOCKET" ]] && break
    sleep 0.1
  done
  if [[ ! -S "$NET_SOCKET" ]]; then
    echo "gvproxy did not open $NET_SOCKET; see $GVPROXY_LOG"
    exit 1
  fi
fi

"${QEMU_WRAP[@]}" "${QEMU[@]}" "${QEMU_ARGS[@]}"
