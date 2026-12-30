# macOS: confine both processes with the Seatbelt sandbox. The
# profiles deny by default and allow exactly what each process was
# seen to need: its closure, the run directory files it uses, and
# the files it was given. QEMU has no host network at all, only
# the two unix sockets, and cannot fork or exec: the monitor's
# `migrate exec:` lands on the sandbox. gvproxy binds only the
# `--port` forwards, dials no address of the host, and reaches no
# unix socket but the resolver. A later rule wins over an earlier
# one. Seatbelt matches canonical paths, hence the readlink -f.
#
# The allowlists come from the denials the unified log reports:
#   log stream --predicate 'sender == "Sandbox"'
# Every rule answers a denial that broke something. What stays
# denied is what the processes work without: logging and
# diagnostics services, OS version and CPU feature sysctls (gvproxy
# only; QEMU asserts on those), the working directory, and for the
# display DiskArbitration, directory services, and the Dock.
configure_sandbox() {
  QEMU_WRAP=()
  GVPROXY_WRAP=()
  [[ "${argc_no_sandbox:-0}" -eq 1 ]] && SANDBOX=0
  if [[ "$SANDBOX" -eq 1 ]]; then
    # Escape Scheme string delimiters; keep other bytes literal. Seatbelt
    # does not interpret JSON's \uXXXX escapes as Unicode characters.
    sb_string() {
      local value=$1
      value=${value//\\/\\\\}
      value=${value//\"/\\\"}
      printf '"%s"' "$value"
    }
    sb_literal() {
      printf '(literal %s)' "$(sb_string "$1")"
    }
    # The terminal of the serial console, if there is one.
    TTY_DEV=$(tty 2>/dev/null || true)
    TTY_RULE=""
    [[ "$TTY_DEV" == /dev/* ]] && TTY_RULE=$(sb_literal "$TTY_DEV")
    # The run directory, escaped for a regex.
    TMPDIR_RE=$(printf '%s' "$TMPDIR" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
    # Pass regex filters ordinary Scheme strings. #"..." regex literals
    # preserve backslashes instead of decoding the string escaping below.
    TMPDISK_RE=$(sb_string "^$TMPDIR_RE/vl\\.")
    MEMFD_RE=$(sb_string "^$TMPDIR_RE/memfd-")
    # One (subpath ...) per store path of a closure.
    store_paths() {
      while read -r path; do printf '(subpath %s) ' "$(sb_string "$path")"; done < "$1/store-paths"
    }
    # One (literal ...) per ancestor directory of a path: QEMU stats
    # its way down to the files it opens.
    ancestors() {
      local path=$1
      while [[ "$path" != / ]]; do
        path=$(dirname "$path")
        printf '%s ' "$(sb_literal "$path")"
      done
    }
    FILE_READ_RULES=()
    for file_path in "${FILE_PATHS[@]}"; do
      FILE_READ_RULES+=("(allow file-read* $(sb_literal "$file_path"))")
    done
    {
      echo "(version 1)"
      echo "(deny default)"
      echo "(allow process-exec (literal \"${QEMU[0]}\"))"
      echo "(allow file-read* file-map-executable $(store_paths "$QEMU_CLOSURE"))"
      # dyld reads the root directory; libSystem reads two sysctls at
      # init. QEMU asserts unless the CPU feature sysctls answer, and
      # sizes its coroutine stacks from the page size.
      echo "(allow file-read* (literal \"/\"))"
      echo "(allow sysctl-read (sysctl-name \"kern.bootargs\") (sysctl-name \"security.mac.lockdown_mode_state\") (sysctl-name-prefix \"hw.optional.\") (sysctl-name \"hw.pagesize_compat\") (sysctl-name \"hw.cachelinesize\") (sysctl-name \"machdep.cpu.brand_string\"))"
      for file_path in "${BOOT_FILES[@]}"; do
        echo "(allow file-read* $(sb_literal "$file_path"))"
        echo "(allow file-read-metadata $(ancestors "$file_path"))"
      done
      echo "(allow file-read* $(sb_literal "$TMPDIR/store.img") $(sb_literal "$STORE_IMAGE"))"
      echo "(allow file-read-metadata $(ancestors "$TMPDIR/store.img") $(ancestors "$STORE_IMAGE") $(ancestors "$NIX_DISK_IMAGE") $(ancestors "${QEMU[0]}"))"
      echo "(allow file-read* file-write* $(sb_literal "$NIX_DISK_IMAGE"))"
      printf '%s\n' "${FILE_READ_RULES[@]}"
      # /dev/null: QEMU opens it read-write to probe file locking.
      echo "(allow file-read* file-write* (literal \"/dev/null\"))"
      # Entropy for virtio-rng.
      echo "(allow file-read* (literal \"/dev/urandom\"))"
      echo "(allow file-read* file-write* file-ioctl $TTY_RULE)"
      # The sockets: QEMU serves the monitor and dials gvproxy.
      echo "(allow file-write* $(sb_literal "$MONITOR_SOCKET"))"
      echo "(allow network-bind network-inbound $(sb_literal "$MONITOR_SOCKET"))"
      if [[ "$NETWORK" -eq 1 ]]; then
        echo "(allow network-outbound $(sb_literal "$NET_SOCKET"))"
      fi
      if [[ "$EPHEMERAL" -eq 1 ]]; then
        # The temporary disk of -snapshot.
        echo "(allow file-read* file-write* (regex $TMPDISK_RE))"
      fi
      if [[ "${argc_gui:-0}" -eq 1 ]]; then
        # The Cocoa display: the window server, rendering, input, and
        # the pasteboard for --clipboard.
        # virtio-gpu backs its memory with a memfd, a file on macOS.
        echo "(allow file-read* file-write* (regex $MEMFD_RE))"
        # AppKit loads bundles, nibs and ICU data from the system volume,
        # and the appearance from the system-wide defaults.
        echo "(allow file-read-metadata (literal \"/System\") (literal \"/usr\") (literal \"/usr/share\") (literal \"/Library\") (literal \"/Library/Preferences\"))"
        echo "(allow file-read* (subpath \"/System/Library\") (subpath \"/usr/share/icu\") (literal \"/Library/Preferences/.GlobalPreferences.plist\"))"
        # The objc runtime dlopens this one library outside the dyld cache.
        echo "(allow file-read-metadata (literal \"/usr/lib\"))"
        echo "(allow file-read* file-map-executable (literal \"/usr/lib/libobjc-trampolines.dylib\"))"
        echo "(allow mach-lookup"
        echo "  (global-name \"com.apple.windowserver.active\")"
        echo "  (global-name \"com.apple.windowmanager.server\")"
        echo "  (global-name \"com.apple.CARenderServer\")"
        echo "  (global-name \"com.apple.ViewBridgeAuxiliary\")"
        echo "  (global-name \"com.apple.MTLCompilerService\")"
        echo "  (global-name \"com.apple.pasteboard.1\")"
        echo "  (global-name \"com.apple.iohideventsystem\")"
        echo "  (global-name \"com.apple.hiservices-xpcservice\")"
        echo "  (global-name \"com.apple.coreservices.launchservicesd\")"
        # Without the database, LaunchServices retries its registration in a
        # tight loop.
        echo "  (global-name \"com.apple.lsd.mapdb\")"
        echo "  (global-name \"com.apple.lsd.modifydb\"))"
        # AppKit needs Metal to draw the Cocoa view on recent macOS. Denying
        # the GPU leaves a gray window even when the guest framebuffer is
        # populated. AGX queries physical memory and compiles its shaders;
        # denying either dependency makes the renderer abort at startup.
        echo "(allow sysctl-read (sysctl-name \"hw.memsize\"))"
        echo "(allow iokit-open-user-client (iokit-user-client-class \"IOSurfaceRootUserClient\") (iokit-user-client-class \"IOHIDParamUserClient\") (iokit-user-client-class \"AGXDeviceUserClient\"))"
      fi
    } > "$TMPDIR/qemu.sb"
    [[ "$NETWORK" -eq 1 ]] && {
      echo "(version 1)"
      echo "(deny default)"
      echo "(allow process-exec (literal \"$GVPROXY\"))"
      echo "(allow file-read* file-map-executable $(store_paths "$GVPROXY_CLOSURE"))"
      # dyld reads the root directory; libSystem reads two sysctls at
      # init; the Go runtime reads two more.
      echo "(allow file-read* (literal \"/\"))"
      echo "(allow sysctl-read (sysctl-name \"kern.bootargs\") (sysctl-name \"security.mac.lockdown_mode_state\") (sysctl-name \"hw.ncpu\") (sysctl-name \"hw.pagesize_compat\"))"
      # denyHostAccess lists the interface addresses through the routing table.
      echo "(allow sysctl-read (sysctl-name-prefix \"net.routetable.\"))"
      echo "(allow file-read* $(sb_literal "$GVPROXY_CONFIG"))"
      # The log is opened read-write.
      echo "(allow file-read* file-write* $(sb_literal "$GVPROXY_LOG"))"
      echo "(allow file-write* $(sb_literal "$NET_SOCKET"))"
      # The resolver: /etc/resolv.conf is a symlink through /var into
      # /var/run, and Go stats it before choosing how to resolve.
      echo "(allow file-read-metadata (literal \"/etc\") (literal \"/var\"))"
      echo "(allow file-read* (literal \"/private/etc/resolv.conf\") (literal \"/private/var/run/resolv.conf\"))"
      # The DHCP server draws its transaction IDs from here.
      echo "(allow file-read* (literal \"/dev/urandom\"))"
      echo "(allow network-bind network-inbound $(sb_literal "$NET_SOCKET"))"
      echo "(allow network-outbound (remote ip \"*:*\"))"
      # DNS goes through the system resolver, a unix socket.
      echo "(allow network-outbound (literal \"/private/var/run/mDNSResponder\"))"
      # "localhost" covers every address of the host, not only loopback.
      echo "(deny network-outbound (remote ip \"localhost:*\"))"
      printf '%s\n' "${BIND_RULES[@]}"
    } > "$TMPDIR/gvproxy.sb"
    QEMU_WRAP=(/usr/bin/sandbox-exec -f "$TMPDIR/qemu.sb")
    GVPROXY_WRAP=(/usr/bin/sandbox-exec -f "$TMPDIR/gvproxy.sb")
  fi
}
