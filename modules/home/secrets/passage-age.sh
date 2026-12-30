args=("$@")
decrypt=false
for arg in "$@"; do
  case "$arg" in
    -d | --decrypt) decrypt=true ;;
  esac
done
if "$decrypt"; then
  identity_dir=$(mktemp -d)
  trap 'rm -rf "$identity_dir"' EXIT
  if ! age-plugin-yubikey --identity > "$identity_dir/connected"; then
    : > "$identity_dir/connected"
  fi
  awk '
    # Version 0.6 prints a new stub and the legacy public recipient.
    FILENAME == ARGV[1] {
      connected[$1] = 1
      if ($NF ~ /^age1yubikey1/) legacy[$NF] = 1
      next
    }
    $1 ~ /^AGE-PLUGIN-YUBIKEY-/ {
      if ($1 in connected || previous in legacy) print $1
      previous = ""
      next
    }
    { previous = $NF; print }
  ' "$identity_dir/connected" "$identities" > "$identity_dir/identities"
  if ! grep -q '^[^#[:space:]]' "$identity_dir/identities"; then
    echo "passage: no configured identity is available; connect a configured YubiKey" >&2
    exit 1
  fi
  for i in "${!args[@]}"; do
    if [[ "${args[i]}" == "$identities" ]]; then
      args[i]="$identity_dir/identities"
    fi
  done
  "$age" "${args[@]}"
  exit $?
fi
exec "$age" "${args[@]}"
