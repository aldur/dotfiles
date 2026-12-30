# Pass only wrapper arguments to argc. It interprets "help" even after "--".
has_flag() {
  local value=$1 flag
  shift
  for flag in "$@"; do
    if [[ "$value" == "$flag" ]]; then return 0; fi
  done
  return 1
}

wrapper_args=()
sandbox_args=()
while (( $# )); do
  if [[ "$1" == -- ]]; then
    shift
    break
  elif has_flag "$1" "${prefix_flags[@]}"; then
    launch+=("$1")
  elif has_flag "$1" "${sandbox_flags[@]}"; then
    sandbox_args+=("$1")
  elif has_flag "${1%%=*}" "${sandbox_options[@]}"; then
    sandbox_args+=("$1")
    if [[ "$1" != *=* ]]; then
      if (( $# < 2 )); then
        echo "$agent-yolo: $1 requires a value" >&2
        exit 1
      fi
      wrapper_args+=("$1")
      shift
      sandbox_args+=("$1")
    fi
  elif ! has_flag "$1" -h --help "${wrapper_flags[@]}"; then
    break
  fi
  wrapper_args+=("$1")
  shift
done
eval "$(argc --argc-eval "$0" "${wrapper_args[@]}" --)"
