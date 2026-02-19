#!/usr/bin/env bash
set -u -o pipefail

# GhostLoop — a continuous AI development loop
#
# Goals:
# - Drive build iteration via one or more AI backends.
# - Detect usage/rate-limit signals and cool down that provider.
# - Fall back through configured backends in non-interactive modes.
# - Run indefinitely (or for N iterations) with persistent state.
# - Load per-project config from .ghostloop.json when present.

ROOT=${ROOT:-"."}
ROOT="$(cd "$ROOT" && pwd)"

ITERATIONS=${1:-0} # 0 = run forever
SLEEP_SECONDS=${SLEEP_SECONDS:-20}
NO_PROVIDER_SLEEP_SECONDS=${NO_PROVIDER_SLEEP_SECONDS:-60}

SYSTEM_PROMPT_FILE=${SYSTEM_PROMPT_FILE:-"$ROOT/PROMPT.md"}
OUT_DIR=${OUT_DIR:-"$ROOT/out/ghostloop"}
STATE_DIR=${STATE_DIR:-"$OUT_DIR/state"}
LOG_DIR=${LOG_DIR:-"$OUT_DIR/logs"}

BACKENDS=${BACKENDS:-"claude"}

MAX_FILE_LINES=${MAX_FILE_LINES:-220}
MAX_TOTAL_SNAPSHOT_KB=${MAX_TOTAL_SNAPSHOT_KB:-768}
INCLUDE_DIRS=${INCLUDE_DIRS:-"src"}

# Default provider models (override via env or .ghostloop.json)
CODEX_MODEL=${CODEX_MODEL:-"gpt-5.2-codex"}
CLAUDE_MODEL=${CLAUDE_MODEL:-"claude-opus-4-6"}
GEMINI_MODEL=${GEMINI_MODEL:-"gemini-2.0-flash"}
OPENAI_MODEL=${OPENAI_MODEL:-"gpt-4o"}
OLLAMA_MODEL=${OLLAMA_MODEL:-"llama3.2"}
CUSTOM_SCRIPT=${CUSTOM_SCRIPT:-""}

# Provider behavior flags
CODEX_FULL_AUTO="0"
CODEX_BYPASS_SANDBOX="1"
CLAUDE_BYPASS_PERMISSIONS="1"
GEMINI_YOLO="1"

# Usage allowance awareness (soft caps, 0 = unlimited)
CODEX_MAX_CALLS_PER_DAY=${CODEX_MAX_CALLS_PER_DAY:-0}
CLAUDE_MAX_CALLS_PER_DAY=${CLAUDE_MAX_CALLS_PER_DAY:-0}
GEMINI_MAX_CALLS_PER_DAY=${GEMINI_MAX_CALLS_PER_DAY:-0}
OPENAI_MAX_CALLS_PER_DAY=${OPENAI_MAX_CALLS_PER_DAY:-0}
OLLAMA_MAX_CALLS_PER_DAY=${OLLAMA_MAX_CALLS_PER_DAY:-0}
CUSTOM_MAX_CALLS_PER_DAY=${CUSTOM_MAX_CALLS_PER_DAY:-0}

# Cooldowns (seconds)
DEFAULT_LIMIT_COOLDOWN_SECONDS=${DEFAULT_LIMIT_COOLDOWN_SECONDS:-1800}
DEFAULT_ERROR_COOLDOWN_SECONDS=${DEFAULT_ERROR_COOLDOWN_SECONDS:-120}
DEFAULT_AUTH_COOLDOWN_SECONDS=${DEFAULT_AUTH_COOLDOWN_SECONDS:-21600}

# Optional controls
CLAUDE_MAX_BUDGET_USD=${CLAUDE_MAX_BUDGET_USD:-}
APPLY_PATCHES=${APPLY_PATCHES:-0}
AUTO_COMMIT=${AUTO_COMMIT:-0}
DRY_RUN=${DRY_RUN:-0}

# Memory-aware prompt controls
MEMORY_AWARE_PROMPT=${MEMORY_AWARE_PROMPT:-1}
MEMORY_SERVER_NAME=${MEMORY_SERVER_NAME:-"shared-memory"}
MEMORY_NAMESPACE_PREFIX=${MEMORY_NAMESPACE_PREFIX:-""}
MEMORY_NAMESPACE=${MEMORY_NAMESPACE:-""}
MEMORY_TOKEN_BUDGET=${MEMORY_TOKEN_BUDGET:-450}


ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
epoch() { date +%s; }

auto_detect_namespace_prefix() {
  local remote url org repo
  remote="$(cd "$ROOT" && git remote get-url origin 2>/dev/null || true)"
  if [ -z "$remote" ]; then echo "local/$(basename "$ROOT")"; return; fi
  url="${remote%.git}"; url="${url##*@}"; url="${url#*://}"; url="${url/://}"
  org="$(echo "$url" | awk -F/ '{print $(NF-1)}')"
  repo="$(echo "$url" | awk -F/ '{print $NF}')"
  if [ -n "$org" ] && [ -n "$repo" ]; then echo "$org/$repo"
  else echo "local/$(basename "$ROOT")"; fi
}

default_memory_namespace() {
  if [ -n "$MEMORY_NAMESPACE" ]; then
    echo "$MEMORY_NAMESPACE"
    return
  fi
  local prefix branch
  prefix="${MEMORY_NAMESPACE_PREFIX:-"$(auto_detect_namespace_prefix)"}"
  branch="$(cd "$ROOT" && git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
  branch="${branch:-main}"
  branch="$(echo "$branch" | tr " " "-" | tr -cd "[:alnum:]_./-")"
  echo "$prefix/$branch/build-loop"
}

log() {
  printf "[%s] %s\n" "$(ts)" "$*" | tee -a "$LOG_DIR/loop.log"
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing dependency: $1" >&2
    exit 1
  }
}

provider_exists() {
  case "$1" in
    codex) command -v codex >/dev/null 2>&1 ;;
    claude) command -v claude >/dev/null 2>&1 ;;
    gemini) command -v gemini >/dev/null 2>&1 ;;
    openai) command -v llm >/dev/null 2>&1 || [ -n "${OPENAI_API_KEY:-}" ] ;;
    aider) command -v aider >/dev/null 2>&1 ;;
    ollama) command -v ollama >/dev/null 2>&1 ;;
    custom) [ -n "$CUSTOM_SCRIPT" ] && [ -x "$CUSTOM_SCRIPT" ] ;;
    *) return 1 ;;
  esac
}

provider_state_file() { echo "$STATE_DIR/$1.state"; }

set_provider_state() {
  local provider="$1" cooldown_until="$2" reason="$3"
  local file
  file="$(provider_state_file "$provider")"
  reason="$(printf "%s" "$reason" | tr '\n' ' ' | cut -c1-240)"
  {
    echo "cooldown_until=$cooldown_until"
    echo "reason=$reason"
    echo "updated_at=$(ts)"
  } >"$file"
}

get_provider_cooldown_until() {
  local file line
  file="$(provider_state_file "$1")"
  if [ ! -f "$file" ]; then
    echo "0"
    return
  fi
  line="$(sed -n 's/^cooldown_until=//p' "$file" | head -n1)"
  if [[ "$line" =~ ^[0-9]+$ ]]; then
    echo "$line"
  else
    echo "0"
  fi
}

get_provider_reason() {
  local file line
  file="$(provider_state_file "$1")"
  if [ ! -f "$file" ]; then
    echo ""
    return
  fi
  line="$(sed -n 's/^reason=//p' "$file" | head -n1)"
  echo "$line"
}

provider_daily_cap() {
  case "$1" in
    codex) echo "$CODEX_MAX_CALLS_PER_DAY" ;;
    claude) echo "$CLAUDE_MAX_CALLS_PER_DAY" ;;
    gemini) echo "$GEMINI_MAX_CALLS_PER_DAY" ;;
    openai) echo "$OPENAI_MAX_CALLS_PER_DAY" ;;
    aider) echo "0" ;;
    ollama) echo "$OLLAMA_MAX_CALLS_PER_DAY" ;;
    custom) echo "$CUSTOM_MAX_CALLS_PER_DAY" ;;
    *) echo "0" ;;
  esac
}

provider_count_file_today() {
  local provider="$1" day
  day="$(date -u +%Y%m%d)"
  echo "$STATE_DIR/${provider}_calls_${day}.count"
}

provider_calls_today() {
  local f
  f="$(provider_count_file_today "$1")"
  if [ -f "$f" ]; then
    cat "$f"
  else
    echo "0"
  fi
}

provider_increment_calls() {
  local provider="$1" f n
  f="$(provider_count_file_today "$provider")"
  n="$(provider_calls_today "$provider")"
  n=$((n + 1))
  echo "$n" >"$f"
}

is_rate_or_quota_error_file() {
  local f="$1"
  grep -Eqi \
    "rate limit|rate-limit|quota|usage limit|exceeded.*(usage|quota|limit)|too many requests|http[[:space:]]*429|status[[:space:]]*429|try again in|retry after|insufficient credits|credit balance|billing" \
    "$f"
}

is_auth_error_file() {
  local f="$1"
  grep -Eqi \
    "not logged in|login required|unauthorized|authentication|invalid api key|forbidden|permission denied|status[[:space:]]*401|status[[:space:]]*403" \
    "$f"
}

extract_retry_seconds_file() {
  local f="$1"
  local text h m s total
  text="$(tr '[:upper:]' '[:lower:]' <"$f" | tr '\n' ' ')"

  h="$(printf "%s" "$text" | grep -Eo '[0-9]+[[:space:]]*h(our|ours)?' | head -n1 | grep -Eo '[0-9]+' || true)"
  m="$(printf "%s" "$text" | grep -Eo '[0-9]+[[:space:]]*m(in|ins|inute|inutes)?' | head -n1 | grep -Eo '[0-9]+' || true)"
  s="$(printf "%s" "$text" | grep -Eo '[0-9]+[[:space:]]*s(ec|ecs|econd|econds)?' | head -n1 | grep -Eo '[0-9]+' || true)"

  h="${h:-0}"
  m="${m:-0}"
  s="${s:-0}"
  total=$((h * 3600 + m * 60 + s))
  if [ "$total" -gt 0 ]; then
    echo "$total"
  else
    echo "$DEFAULT_LIMIT_COOLDOWN_SECONDS"
  fi
}

build_snapshot() {
  local iter="$1" snap="$2"
  {
    echo "REPO SNAPSHOT"
    echo "timestamp: $(ts)"
    echo "iteration: $iter"
    echo
    echo "GIT STATUS:"
    (cd "$ROOT" && git status --short || true)
    echo
    echo "RECENT COMMITS:"
    (cd "$ROOT" && git log --oneline -n 12 || true)
    echo
    echo "NOTE: max ${MAX_FILE_LINES} lines per file."
    echo

    for d in $INCLUDE_DIRS; do
      if [ -d "$ROOT/$d" ]; then
        find "$ROOT/$d" -type f -print | sort | while read -r f; do
          rel="${f#$ROOT/}"
          echo "----- FILE: $rel -----"
          sed -n "1,${MAX_FILE_LINES}p" "$f"
          echo
        done
      fi
    done
  } >"$snap"

  local snap_kb
  snap_kb="$(wc -c <"$snap" | awk '{print int($1/1024)}')"
  if [ "$snap_kb" -gt "$MAX_TOTAL_SNAPSHOT_KB" ]; then
    log "Snapshot ${snap_kb}KB exceeds cap ${MAX_TOTAL_SNAPSHOT_KB}KB; truncating."
    head -c "$((MAX_TOTAL_SNAPSHOT_KB * 1024))" "$snap" >"$snap.tmp"
    mv "$snap.tmp" "$snap"
  fi
}

build_prompt_input() {
  local iter="$1" snap="$2" out="$3"
  local mem_namespace
  mem_namespace="$(default_memory_namespace)"

  {
    cat "$SYSTEM_PROMPT_FILE"

    if [ "$MEMORY_AWARE_PROMPT" = "1" ]; then
      echo
      echo "Shared memory requirements (MCP server: $MEMORY_SERVER_NAME):"
      echo "- Namespace: $mem_namespace"
      echo "- Before coding, call memory_get_context_pack(namespace=\"$mem_namespace\", query=\"current iteration goal\", token_budget=$MEMORY_TOKEN_BUDGET)"
      echo "- Before coding, call memory_search(namespace=\"$mem_namespace\", query=\"relevant module names and prior fixes\", k=8)"
      echo "- During work, write important findings with memory_write(...)."
      echo "- At iteration end, always write one outcome memory with files changed + verification result."
      echo "- Promote durable decisions with memory_promote(..., target_scope=\"long\")."
      echo "- If memory calls fail, continue implementation and retry one final memory_write before completion."
    fi

    echo "Loop metadata:"
    echo "- iteration: $iter"
    echo "- timestamp: $(ts)"
    echo
    echo "Repository snapshot:"
    cat "$snap"
  } >"$out"
}

run_codex() {
  local prompt="$1" resp="$2" stdout_log="$3" stderr_log="$4"
  local -a args
  args=(exec --cd "$ROOT" --skip-git-repo-check)
  if [ "$CODEX_FULL_AUTO" = "1" ]; then
    args+=(--full-auto)
  fi
  if [ "$CODEX_BYPASS_SANDBOX" = "1" ]; then
    args+=(--dangerously-bypass-approvals-and-sandbox)
  fi
  if [ -n "$CODEX_MODEL" ]; then
    args+=(--model "$CODEX_MODEL")
  fi
  args+=(--output-last-message "$resp" -)

  if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY_RUN] codex ${args[*]}" >"$stdout_log"
    echo "DRY_RUN codex response." >"$resp"
    : >"$stderr_log"
    return 0
  fi

  cat "$prompt" | codex "${args[@]}" >"$stdout_log" 2>"$stderr_log"
}

run_claude() {
  local prompt="$1" resp="$2" stderr_log="$3"
  local -a args
  args=(-p)
  if [ -n "$CLAUDE_MODEL" ]; then
    args+=(--model "$CLAUDE_MODEL")
  fi
  if [ "$CLAUDE_BYPASS_PERMISSIONS" = "1" ]; then
    args+=(--dangerously-skip-permissions)
  fi
  if [ -n "$CLAUDE_MAX_BUDGET_USD" ]; then
    args+=(--max-budget-usd "$CLAUDE_MAX_BUDGET_USD")
  fi

  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY_RUN claude response." >"$resp"
    : >"$stderr_log"
    return 0
  fi

  cat "$prompt" | claude "${args[@]}" >"$resp" 2>"$stderr_log"
}

run_gemini() {
  local prompt="$1" resp="$2" stderr_log="$3"
  local -a args
  args=(-p "" -o text)
  if [ -n "$GEMINI_MODEL" ]; then
    args+=(--model "$GEMINI_MODEL")
  fi
  if [ "$GEMINI_YOLO" = "1" ]; then
    args+=(--yolo)
  fi

  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY_RUN gemini response." >"$resp"
    : >"$stderr_log"
    return 0
  fi

  args+=(--sandbox=false)

  cat "$prompt" | gemini "${args[@]}" >"$resp" 2>"$stderr_log"
}

maybe_apply_patch() {
  local provider="$1" iter="$2" resp="$3"
  local patch="$OUT_DIR/iter_${iter}_${provider}.patch"
  if [ "$APPLY_PATCHES" != "1" ]; then
    return 0
  fi

  awk '/^BEGIN_PATCH$/,/^END_PATCH$/' "$resp" | sed '1d;$d' >"$patch" || true
  if [ ! -s "$patch" ]; then
    log "No BEGIN_PATCH/END_PATCH block found; skipping apply."
    return 0
  fi

  if (cd "$ROOT" && git apply --whitespace=nowarn "$patch"); then
    log "Applied patch from $provider at iteration $iter."
    if [ "$AUTO_COMMIT" = "1" ] && [ -d "$ROOT/.git" ]; then
      (cd "$ROOT" && git add . && git commit -m "ghostloop: iteration $iter via $provider" >/dev/null 2>&1 || true)
    fi
  else
    log "Patch failed to apply: $patch"
    return 1
  fi
}

pick_backend() {
  local now provider cooldown cap calls
  now="$(epoch)"
  IFS=',' read -r -a PROVIDERS <<<"$BACKENDS"
  for provider in "${PROVIDERS[@]}"; do
    provider="$(echo "$provider" | awk '{print tolower($0)}' | tr -d ' ')"
    [ -z "$provider" ] && continue

    if ! provider_exists "$provider"; then
      continue
    fi

    cap="$(provider_daily_cap "$provider")"
    calls="$(provider_calls_today "$provider")"
    if [[ "$cap" =~ ^[0-9]+$ ]] && [ "$cap" -gt 0 ] && [ "$calls" -ge "$cap" ]; then
      continue
    fi

    cooldown="$(get_provider_cooldown_until "$provider")"
    if [ "$now" -lt "$cooldown" ]; then
      continue
    fi

    echo "$provider"
    return
  done
  echo ""
}

soonest_backend_ready_in() {
  local now provider cooldown remaining min
  now="$(epoch)"
  min=0
  IFS=',' read -r -a PROVIDERS <<<"$BACKENDS"
  for provider in "${PROVIDERS[@]}"; do
    provider="$(echo "$provider" | awk '{print tolower($0)}' | tr -d ' ')"
    [ -z "$provider" ] && continue
    provider_exists "$provider" || continue
    cooldown="$(get_provider_cooldown_until "$provider")"
    if [ "$cooldown" -gt "$now" ]; then
      remaining=$((cooldown - now))
      if [ "$min" -eq 0 ] || [ "$remaining" -lt "$min" ]; then
        min="$remaining"
      fi
    fi
  done
  if [ "$min" -eq 0 ]; then
    echo "$NO_PROVIDER_SLEEP_SECONDS"
  else
    if [ "$min" -lt 5 ]; then
      echo "5"
    else
      echo "$min"
    fi
  fi
}

run_one_iteration() {
  local iter="$1"
  local provider snap prompt_input resp stdout_log stderr_log combined rc cooldown now reason

  provider="$(pick_backend)"
  if [ -z "$provider" ]; then
    cooldown="$(soonest_backend_ready_in)"
    log "No backend currently available; sleeping ${cooldown}s."
    sleep "$cooldown"
    return 0
  fi

  snap="$OUT_DIR/snapshot_${iter}.txt"
  prompt_input="$OUT_DIR/prompt_${iter}.txt"
  resp="$OUT_DIR/iter_${iter}_${provider}.md"
  stdout_log="$LOG_DIR/iter_${iter}_${provider}.stdout.log"
  stderr_log="$LOG_DIR/iter_${iter}_${provider}.stderr.log"
  combined="$LOG_DIR/iter_${iter}_${provider}.combined.log"

  log "Iteration $iter using backend=$provider"
  build_snapshot "$iter" "$snap"
  build_prompt_input "$iter" "$snap" "$prompt_input"

  rc=0
  case "$provider" in
    codex) run_codex "$prompt_input" "$resp" "$stdout_log" "$stderr_log" || rc=$? ;;
    claude) run_claude "$prompt_input" "$resp" "$stderr_log" || rc=$? ;;
    gemini) run_gemini "$prompt_input" "$resp" "$stderr_log" || rc=$? ;;
    *) log "Unknown backend: $provider"; rc=2 ;;
  esac

  {
    [ -f "$stdout_log" ] && cat "$stdout_log"
    [ -f "$stderr_log" ] && cat "$stderr_log"
    [ -f "$resp" ] && cat "$resp"
  } >"$combined"

  if [ "$rc" -eq 0 ] && [ -s "$resp" ] && ! is_rate_or_quota_error_file "$combined"; then
    provider_increment_calls "$provider"
    set_provider_state "$provider" "0" "ok"
    log "Success from $provider. Response: ${resp#$ROOT/}"
    tail -n 10 "$resp" | sed 's/^/  /'
    maybe_apply_patch "$provider" "$iter" "$resp" || true
    sleep "$SLEEP_SECONDS"
    return 0
  fi

  now="$(epoch)"
  if is_rate_or_quota_error_file "$combined"; then
    cooldown="$(extract_retry_seconds_file "$combined")"
    reason="rate/quota limit detected"
    set_provider_state "$provider" "$((now + cooldown))" "$reason"
    log "Backend $provider hit a usage/rate limit. Cooling down for ${cooldown}s."
  elif is_auth_error_file "$combined"; then
    cooldown="$DEFAULT_AUTH_COOLDOWN_SECONDS"
    reason="auth/login issue detected"
    set_provider_state "$provider" "$((now + cooldown))" "$reason"
    log "Backend $provider has auth issue. Cooling down for ${cooldown}s."
  else
    cooldown="$DEFAULT_ERROR_COOLDOWN_SECONDS"
    reason="generic error (rc=$rc)"
    set_provider_state "$provider" "$((now + cooldown))" "$reason"
    log "Backend $provider failed (rc=$rc). Cooling down for ${cooldown}s."
  fi

  log "stderr log: ${stderr_log#$ROOT/}"
  sleep 2
  return 0
}

main() {
  need_cmd awk
  need_cmd sed
  need_cmd find
  need_cmd wc
  need_cmd head
  need_cmd tail
  need_cmd git

  mkdir -p "$OUT_DIR" "$STATE_DIR" "$LOG_DIR"

  if [ ! -f "$SYSTEM_PROMPT_FILE" ]; then
    echo "Missing system prompt file: $SYSTEM_PROMPT_FILE" >&2
    exit 1
  fi

  if [ ! -d "$ROOT/.git" ]; then
    log "Warning: $ROOT is not a git repo; continuing anyway."
  fi

  log "GhostLoop starting."
  log "root=$ROOT iterations=${ITERATIONS} backends=$BACKENDS"
  log "output=$OUT_DIR prompt=$SYSTEM_PROMPT_FILE"

  local provider
  IFS=',' read -r -a PROVIDERS <<<"$BACKENDS"
  for provider in "${PROVIDERS[@]}"; do
    provider="$(echo "$provider" | awk '{print tolower($0)}' | tr -d ' ')"
    [ -z "$provider" ] && continue
    if provider_exists "$provider"; then
      log "backend available: $provider"
    else
      log "backend missing: $provider"
    fi
  done

  local i=1
  if [ "$ITERATIONS" -eq 0 ]; then
    while true; do
      run_one_iteration "$i"
      i=$((i + 1))
    done
  else
    while [ "$i" -le "$ITERATIONS" ]; do
      run_one_iteration "$i"
      i=$((i + 1))
    done
  fi
}

main "$@"
