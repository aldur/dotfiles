# argc treats "help" as launcher help even after "--". Keep client arguments opaque.
sandbox_args=()
prepare_args=()
profiles=()
no_sandbox=0
while (( $# )); do
  if [[ "$1" == -h || "$1" == --help ]]; then
    eval "$(argc --argc-eval "$0" --help)"
  fi
  [[ "$1" =~ ^--([a-z][a-z0-9-]*)(=.*)?$ ]] || break
  name=${BASH_REMATCH[1]}
  route=${routes[$name]-}
  if [[ "$route" != option && "$route" != prepare && "$1" == *=* ]]; then break; fi
  case "$route" in
    prefix) launch+=("$1"); routes[$name]=used ;;
    session) session+=("$1"); routes[$name]=used ;;
    host) no_sandbox=1; routes[$name]=used ;;
    used)
      echo "$agent-yolo: --$name cannot be used multiple times" >&2
      exit 1
      ;;
    sandbox) sandbox_args+=("$1") ;;
    option | prepare)
      if [[ "$route" == option ]]; then sandbox_args+=("$1"); else prepare_args+=("$1"); fi
      if [[ "$1" == *=* ]]; then
        value=${1#*=}
      else
        if (( $# < 2 )) || [[ "$2" == -?* ]]; then
          echo "$agent-yolo: $1 requires a value" >&2
          exit 1
        fi
        shift
        value=$1
        if [[ "$route" == option ]]; then sandbox_args+=("$value"); else prepare_args+=("$value"); fi
      fi
      if [[ "$name" == profile ]]; then profiles+=("$value"); fi
      ;;
    *) break ;;
  esac
  shift
done

mode=host
if [[ -n "$sandbox_exe" && "$no_sandbox" == 0 ]]; then
  mode=sandbox
elif (( ${#sandbox_args[@]} || ${#prepare_args[@]} )); then
  echo "$agent-yolo: sandbox options require the agent sandbox to be enabled" >&2
  exit 1
elif [[ "$no_sandbox" == 1 ]]; then
  if [[ -n "$sandbox_exe" ]]; then
    echo "$agent-yolo: WARNING: running on the host, outside the sandbox" >&2
  else
    echo "$agent-yolo: there is no agent sandbox on this host" >&2
  fi
fi

if [[ "${1-}" == -- ]]; then
  shift
elif [[ "${1-}" == update ]]; then
  if [[ "$mode" == sandbox ]]; then
    if [[ -z "$pinned_bin" ]]; then
      echo "$agent-yolo: update the pinned client through Nix" >&2
      exit 1
    fi
    update_client "$@"
  elif (( ${#session[@]} )); then
    session+=(--update)
  fi
fi

if [[ "$mode" == sandbox ]]; then
  if (( ${#session[@]} )); then
    # The session restores terminal signals after the login check.
    launch+=("$coreutils/env" "--block-signal=INT,HUP")
  fi
  if (( ! ${#profiles[@]} )); then
    sandbox_args+=(--profile "$agent")
  fi
  launch+=("$sandbox_exe" "${sandbox_args[@]}" --)
  if [[ -n "$pinned_bin" ]]; then
    launch+=("$coreutils/env" "PATH=$(client_path "$agent" "${profiles[@]}")$PATH")
  fi
else
  command=$host_command
  if [[ -n "$pinned_bin" ]]; then export PATH="$PATH:$pinned_bin"; fi
fi
if (( ${#session[@]} )); then
  cmd=("${launch[@]}" "${session[@]}" "$mode" "$@")
else
  cmd=("${launch[@]}" "$command" "$@")
fi
if [[ "$mode" == sandbox ]] && (( ${#prepare[@]} )); then
  exec "${prepare[@]}" "${#prepare_args[@]}" "${prepare_args[@]}" "${#profiles[@]}" "${profiles[@]}" "$#" "$@" "${cmd[@]}"
fi
exec "${cmd[@]}"
