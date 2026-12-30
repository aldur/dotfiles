state="$HOME/.local/state/nix/agent-clients"

update_client() {
  if (( $# != 1 )); then
    echo "usage: $agent-yolo update" >&2
    exit 1
  fi
  if (( ${#sandbox_args[@]} )); then
    echo "$agent-yolo: update runs on the host and does not accept sandbox options" >&2
    exit 1
  fi
  cd "$HOME"
  "$coreutils/install" -d -m 700 "$state"
  exec "$nix" build --refresh --impure --print-out-paths --out-link "$state/$agent" --file "$updater"
}

client_path() {
  local name candidate
  local -A selected=()
  # The main client has priority over the other profiles.
  for name in "$@"; do
    [[ "$name" =~ ^[a-z0-9-]+$ && -n "${packages[$name]-}" ]] || continue
    [[ -z "${selected[$name]-}" ]] || continue
    selected[$name]=1
    candidate=
    if [[ -L "$state/$name" ]]; then
      candidate=$("$coreutils/readlink" "$state/$name" || true)
    fi
    if [[ "$candidate" =~ ^/nix/store/[a-z0-9]{32}-"${packages[$name]}"-([0-9]+[.][0-9]+[.][0-9]+)$ ]] &&
       [[ -x "$candidate/bin/$name" ]] &&
       printf '%s\n' "${versions[$name]}" "${BASH_REMATCH[1]}" | "$coreutils/sort" -VCu; then
      printf '%s/bin:' "$candidate"
    elif [[ "$name" == "$agent" ]]; then
      printf '%s:' "$pinned_bin"
    fi
  done
}
