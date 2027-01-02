# Use a non-whitespace separator to keep empty fields in position.
IFS=$'\x1f' read -r MODEL DIR LABEL PCT CACHE_PCT < <(
  jq -r '
    def tokens:
      if . < 1000 then tostring else "\(. / 100 | round / 10)k" end;

    .context_window as $ctx |
    $ctx.current_usage as $usage |
    ($ctx.context_window_size // 0) as $size |
    ($usage.cache_read_input_tokens // 0) as $read |
    ($read + ($usage.cache_creation_input_tokens // 0) + ($usage.input_tokens // 0)) as $input |
    (.model.display_name // .model.id // "") as $model |
    (.workspace.current_dir // "" | split("/") | .[-2:] | join("/")) as $dir |

    # agy uses the effective window for used_percentage but reports the raw window size.
    (if .product == "antigravity" then
       if $input > 0 and $size > 0 then
         [$model, $dir, "last input:\($input | tokens)/\($size | tokens) ", ($input * 100 / $size | floor)]
       else
         [$model, $dir, "last input:—", ""]
       end
     else
       (if $model != "" and $size > 0 then "\($model) \($size / 1000 | floor)k" else $model end) as $name |
       [$name, $dir, "", ($ctx.used_percentage // 0 | floor)]
     end) + [if $input > 0 then ($read * 100 / $input | floor) else "" end] |
    join("\u001f")
  ' 2>/dev/null
) || true

GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
CYAN=$'\033[36m'
DIM=$'\033[2m'
RESET=$'\033[0m'

# Use %s so that terminal escape sequences in names stay literal.
printf '%s' "$DIR"
if BRANCH=$(git branch --show-current 2>/dev/null); then
  if [[ -n "$BRANCH" ]]; then printf '%s' " ${GREEN}${BRANCH}${RESET}"; fi
  if REMOTE=$(git remote get-url origin 2>/dev/null) && [[ -n "$REMOTE" ]]; then
    REPO_NAME=$(basename "${REMOTE%.git}")
    printf '%s' " ${CYAN}${REPO_NAME}${RESET}"
  fi
fi

printf '%s' " | ${LABEL}"
if [[ -n "$PCT" ]]; then
  if (( PCT >= 90 )); then
    COLOR=$RED
  elif (( PCT >= 70 )); then
    COLOR=$YELLOW
  else
    COLOR=$GREEN
  fi
  BAR=""
  for ((i = 1; i <= 10; i++)); do
    if (( i * 10 <= PCT )); then BAR+="█"; else BAR+="░"; fi
  done
  printf '%s' "${COLOR}${BAR}${RESET} ${PCT}%"
fi
if [[ -n "$CACHE_PCT" ]]; then
  printf '%s' " ${DIM}cache:${RESET}${GREEN}${CACHE_PCT}%${RESET}"
fi
if [[ -n "$MODEL" ]]; then printf '%s' " ${CYAN}[${MODEL}]${RESET}"; fi
printf '\n'
