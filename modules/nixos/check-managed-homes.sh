# A non-recursive bind of /home omits nested mounts.
mounts=$(findmnt -rn -o TARGET)
shopt -s dotglob nullglob

check_home() {
    local home=$1 root=/home path entry
    local -A selected=() parents=()
    shift
    if mountpoint -q /run/managed-homes/disk; then
        root=/run/managed-homes/disk
    fi
    for path in "$@"; do
        if [[ -L $root/$path || ( -e $root/$path && ! -d $root/$path ) ]]; then
            printf 'Expected a directory at %q\n' "$root/$path" >&2
            return 1
        fi
        selected[$path]=1
        parents[${path%/*}]=1
    done

    if [[ $(findmnt -rnM "/home/$home" -o FSROOT) == "/managed-homes/view/$home" ]]; then
        return
    fi
    while read -r path; do
        if [[ $path == "/home/$home" || $path == "/home/$home/"* ]]; then
            printf 'Check the nested mount at %s before migration.\n' "$path" >&2
            return 1
        fi
    done <<< "$mounts"

    for path in "${!parents[@]}"; do
        for entry in "$root/$path"/*; do
            if [[ ! ${selected["$path/${entry##*/}"]+set} ]]; then
                printf 'Hidden after migration: %q\n' "$entry"
            fi
        done
    done
}
