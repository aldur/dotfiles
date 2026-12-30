encrypt() {
  if ! age -R "$recipients" -o "$1"; then
    rm -f "$1"
    return 1
  fi
}

secure_add() {
  local dir=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -d | --dir)
        if [ "$#" -lt 2 ]; then
          echo "passage: --dir requires an argument" >&2
          return 1
        fi
        dir="$2"
        shift 2
        ;;
      --dir=*)
        dir="${1#--dir=}"
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        echo "passage: unknown flag '$1'" >&2
        return 1
        ;;
      *) break ;;
    esac
  done

  if [ "$#" -ne 1 ]; then
    echo "Usage: passage add [--dir <writable-store>] <name>" >&2
    return 1
  fi
  local name="$1"

  case "$name" in
    /* | *..*)
      echo "passage: invalid name '$name'" >&2
      return 1
      ;;
  esac

  if [ -z "$dir" ]; then
    local root
    if ! root="$(git rev-parse --show-toplevel 2>/dev/null)"; then
      echo "passage: not in a git repo (run from inside the flake, or pass --dir <path>)" >&2
      return 1
    fi
    dir="$root/$store_relative"
  fi

  if ! mkdir -p "$dir"; then
    echo "passage: cannot create $dir" >&2
    return 1
  fi
  if [ ! -w "$dir" ]; then
    echo "passage: $dir is not writable" >&2
    return 1
  fi

  local target="$dir/$name.age"
  if [ -e "$target" ]; then
    echo "passage: already exists: $target" >&2
    return 1
  fi
  mkdir -p "$(dirname "$target")"

  if [ -t 0 ]; then
    local value
    read -rsp "Value for $name: " value
    echo
    if [ -z "$value" ]; then
      echo "passage: empty value rejected" >&2
      return 1
    fi
    # Use the shell builtin to keep the value out of process arguments.
    printf '%s' "$value" | encrypt "$target"
  else
    encrypt "$target"
  fi

  echo "wrote $target"
  echo "next: git add, commit, rebuild"
}

case "${1:-}" in
  add | insert)
    shift
    secure_add "$@"
    ;;
  edit)
    echo "passage: edit not supported (store is read-only)." >&2
    echo "  To rotate: delete the *.age file in your flake, then 'passage add <name>'." >&2
    exit 1
    ;;
  *) exec "$passage_bin" "$@" ;;
esac
