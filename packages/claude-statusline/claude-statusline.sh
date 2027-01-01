input=$(cat)

# One jq pass; degrade to empty/zero on malformed JSON rather than rendering
# nothing. The separator is not IFS whitespace, so an empty field does not
# shift the fields after it.
IFS=$'\x1f' read -r MODEL DIR PCT CTX_SIZE CACHE_READ CACHE_CREATE INPUT < <(
  jq -r '[
    (.model.display_name // .model.id),
    .workspace.current_dir,
    ((.context_window.used_percentage // 0) | floor),
    (.context_window.context_window_size // 0),
    (.context_window.current_usage.cache_read_input_tokens // 0),
    (.context_window.current_usage.cache_creation_input_tokens // 0),
    (.context_window.current_usage.input_tokens // 0)
  ] | map(. // "" | tostring) | join("\u001f")' <<<"$input" 2>/dev/null
) || true
PCT=${PCT:-0}
CTX_SIZE=${CTX_SIZE:-0}
CACHE_READ=${CACHE_READ:-0}
CACHE_CREATE=${CACHE_CREATE:-0}
INPUT=${INPUT:-0}

# Real escape bytes via $'…', so printf '%s' can render them. %b would
# also expand backslash escapes in the JSON-derived fields (directory,
# branch, repo and model names), which is a terminal injection channel.
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
CYAN=$'\033[36m'
DIM=$'\033[2m'
RESET=$'\033[0m'

# Color-coded compact context bar
if [ "$PCT" -ge 90 ]; then
  BAR_COLOR="$RED"
elif [ "$PCT" -ge 70 ]; then
  BAR_COLOR="$YELLOW"
else BAR_COLOR="$GREEN"; fi

BAR_WIDTH=10
FILLED=$((PCT * BAR_WIDTH / 100))
EMPTY=$((BAR_WIDTH - FILLED))
BAR=""
for ((i = 0; i < FILLED; i++)); do BAR="${BAR}█"; done
for ((i = 0; i < EMPTY; i++)); do BAR="${BAR}░"; done

# Git branch
BRANCH=""
if git rev-parse --git-dir >/dev/null 2>&1; then
  BRANCH=$(git branch --show-current 2>/dev/null)
fi

# Repo name
REPO_NAME=""
if git rev-parse --git-dir >/dev/null 2>&1; then
  REMOTE=$(git remote get-url origin 2>/dev/null) || true
  if [ -n "$REMOTE" ]; then
    REPO_NAME=$(basename "${REMOTE%.git}")
  fi
fi

# Show last 2 path segments
DIR_SHORT=$(echo "$DIR" | awk -F/ '{if (NF>2) print $(NF-1)"/"$NF; else print $0}')
printf '%s' "${DIR_SHORT}"
[ -n "$BRANCH" ] && printf '%s' " ${GREEN}${BRANCH}${RESET}"
[ -n "$REPO_NAME" ] && printf '%s' " ${CYAN}${REPO_NAME}${RESET}"

# Cache hit ratio
TOTAL_IN=$((CACHE_READ + CACHE_CREATE + INPUT))
if [ "$TOTAL_IN" -gt 0 ]; then
  CACHE_PCT=$((CACHE_READ * 100 / TOTAL_IN))
  CACHE_INFO=" ${DIM}cache:${RESET}${GREEN}${CACHE_PCT}%${RESET}"
else
  CACHE_INFO=""
fi

printf '%s' " | ${BAR_COLOR}${BAR}${RESET} ${PCT}%${CACHE_INFO}"
if [ -n "$MODEL" ]; then
  if [ "$CTX_SIZE" -gt 0 ]; then
    MODEL+=" $((CTX_SIZE / 1000))k"
  fi
  printf '%s' " ${CYAN}[${MODEL}]${RESET}"
fi
printf '\n'
