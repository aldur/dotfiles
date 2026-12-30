select_client() {
  local name=$1 package=$2 version=$3 candidate
  candidate=$("$coreutils/readlink" "$state/$name" || true)
  if [[ "$candidate" =~ ^/nix/store/[a-z0-9]{32}-"$package"-([0-9]+[.][0-9]+[.][0-9]+)$ ]] &&
     [[ -x "$candidate/bin/$name" ]] &&
     printf '%s\n' "$version" "${BASH_REMATCH[1]}" | "$coreutils/sort" -VCu; then
    client_bin="$candidate/bin:$client_bin"
  elif [[ "$name" == "$agent" ]]; then
    client_bin="$pinned_bin:$client_bin"
  fi
}

prepare_client() {
  local state="$HOME/.local/state/nix/agent-clients" client_bin="" profile
  if [[ "${1-}" == update ]]; then
    if (( $# != 1 )); then
      echo "usage: $agent-yolo update" >&2
      exit 1
    fi
    cd "$HOME"
    "$coreutils/install" -d -m 700 "$state"
    exec "$nix" build --refresh --impure --print-out-paths --out-link "$state/$agent" --file "$updater"
  fi

  # Prepend the main client last so its executable takes precedence.
  for profile in "${argc_profile[@]}"; do
    if [[ "$profile" != "$agent" ]]; then select_profile "$profile"; fi
  done
  select_profile "$agent"
  sandbox+=("$coreutils/env" "PATH=$client_bin$PATH")
}
