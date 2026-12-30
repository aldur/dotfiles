if [[ -z "$sandbox_exe" || "${argc_no_sandbox:-0}" == 1 ]] && (( ${#sandbox_args[@]} )); then
  echo "$agent-yolo: sandbox options require the agent sandbox to be enabled" >&2
  exit 1
fi

if [[ "${argc_no_sandbox:-0}" == 1 ]]; then
  if [[ -n "$sandbox_exe" ]]; then
    echo "$agent-yolo: WARNING: running on the host, outside the sandbox" >&2
  else
    echo "$agent-yolo: there is no agent sandbox on this host" >&2
  fi
  sandbox_exe=
fi

sandbox=()
mode=host
if [[ -n "$sandbox_exe" ]]; then
  mode=sandbox
  sandbox=("$sandbox_exe" "${sandbox_args[@]}")
  if [[ -z "${argc_profile+x}" ]]; then
    sandbox+=(--profile "$agent")
  fi
  sandbox+=(--)
  if [[ -n "$pinned_bin" ]]; then
    prepare_client "$@"
  elif [[ "${1-}" == update ]]; then
    echo "$agent-yolo: update the pinned client through Nix" >&2
    exit 1
  fi
fi

if [[ -n "$pinned_bin" ]]; then export PATH="$PATH:$pinned_bin"; fi
if [[ "$prefer_local" == 1 ]]; then export PATH="$HOME/.local/bin:$PATH"; fi
if [[ "$mode" == host && "${1-}" == update && ${#host_update[@]} -gt 0 ]]; then
  cd "$HOME"
  exec "${launch[@]}" "${host_update[@]}" "$@"
fi
if [[ "${#session[@]}" -gt 0 ]]; then
  if [[ "$mode" == sandbox ]]; then
    # The session restores terminal signals after the login check.
    launch+=("$coreutils/env" "--block-signal=INT,HUP")
  fi
  command=("${session[@]}" "$mode")
fi
exec "${launch[@]}" "${sandbox[@]}" "${command[@]}" "$@"
