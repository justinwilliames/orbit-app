# codex_bridge.sh — shared Codex availability check and Claude fallback.
#
# Sourced (not executed) by scripts/delegate.sh and codex/scripts/codex.sh.
#
# Codex is used only when ALL of these hold:
#   1. the codex binary exists (CODEX_BIN, else `command -v codex`);
#   2. `codex login status` exits 0 and reports "logged in";
#   3. the requested model is listed in ~/.codex/models_cache.json (when that
#      file exists and jq is available to read it).
# PULSAR_CODEX=off forces the Claude fallback.
#
# When Codex is unavailable, callers run the same prompt through `claude -p`
# with a mapped model:
#   implementation / default lanes -> claude-sonnet-5-5
#   review / high-effort lanes     -> claude-opus-5-5
# Override with CLAUDE_FALLBACK_MODEL. The claude binary is CLAUDE_BIN, else
# `command -v claude`, else the newest CLI bundled with the Claude desktop app.
#
# Never prints tokens or auth details: `codex login status` output is only
# pattern-matched, never echoed.

CODEX_BRIDGE_SONNET="${CODEX_BRIDGE_SONNET:-claude-sonnet-5-5}"
CODEX_BRIDGE_OPUS="${CODEX_BRIDGE_OPUS:-claude-opus-5-5}"

# Per-process cache: "<model>|<ok>|<reason>|<bin>"
_CODEX_BRIDGE_CACHE="${_CODEX_BRIDGE_CACHE:-}"

# codex_bridge_preflight <model> [cache-file]
# Sets CODEX_BRIDGE_OK (1|0), CODEX_BRIDGE_REASON, CODEX_BRIDGE_BIN.
# Optional cache-file persists the verdict across processes in one run.
codex_bridge_preflight() {
  local model=${1:-} cache_file=${2:-}
  CODEX_BRIDGE_OK=0
  CODEX_BRIDGE_REASON=""
  CODEX_BRIDGE_BIN=""

  if [[ "${PULSAR_CODEX:-}" == "off" ]]; then
    CODEX_BRIDGE_REASON="PULSAR_CODEX=off"
    return 0
  fi

  local key="${model}|"
  if [[ -n $_CODEX_BRIDGE_CACHE && $_CODEX_BRIDGE_CACHE == "$key"* ]]; then
    IFS='|' read -r _ CODEX_BRIDGE_OK CODEX_BRIDGE_REASON CODEX_BRIDGE_BIN <<<"$_CODEX_BRIDGE_CACHE"
    return 0
  fi
  if [[ -n $cache_file && -f $cache_file ]]; then
    local line; line=$(grep -F -m1 -- "$key" "$cache_file" 2>/dev/null || true)
    if [[ -n $line ]]; then
      IFS='|' read -r _ CODEX_BRIDGE_OK CODEX_BRIDGE_REASON CODEX_BRIDGE_BIN <<<"$line"
      _CODEX_BRIDGE_CACHE=$line
      return 0
    fi
  fi

  local bin="${CODEX_BIN:-}"
  if [[ -z $bin ]]; then
    bin=$(command -v codex 2>/dev/null || true)
  elif [[ $bin != */* ]]; then
    # bare name (e.g. CODEX_BIN=codex from codex.sh's default): resolve on PATH
    bin=$(command -v "$bin" 2>/dev/null || true)
  fi
  if [[ -z $bin || ! -x $bin ]]; then
    CODEX_BRIDGE_REASON="codex not installed"
  else
    local status_out="" rc=0
    status_out=$(/usr/bin/perl -e 'alarm 5; exec @ARGV' "$bin" login status 2>&1 </dev/null) || rc=$?
    shopt -s nocasematch
    if (( rc != 0 )) || [[ $status_out == *"not logged in"* ]] || [[ $status_out != *"logged in"* ]]; then
      CODEX_BRIDGE_REASON="codex not logged in"
    fi
    shopt -u nocasematch
    status_out=""
    if [[ -z $CODEX_BRIDGE_REASON && -n $model ]]; then
      local mc="${CODEX_HOME:-$HOME/.codex}/models_cache.json"
      if [[ -f $mc ]] && command -v jq >/dev/null 2>&1; then
        if ! jq -e --arg m "$model" '[.models[]? | (.slug // .id // empty)] | index($m) != null' "$mc" >/dev/null 2>&1; then
          CODEX_BRIDGE_REASON="model not served: $model"
        fi
      fi
    fi
    if [[ -z $CODEX_BRIDGE_REASON ]]; then
      CODEX_BRIDGE_OK=1
      CODEX_BRIDGE_BIN=$bin
    fi
  fi

  _CODEX_BRIDGE_CACHE="${model}|${CODEX_BRIDGE_OK}|${CODEX_BRIDGE_REASON}|${CODEX_BRIDGE_BIN}"
  if [[ -n $cache_file ]]; then
    printf '%s\n' "$_CODEX_BRIDGE_CACHE" >>"$cache_file" 2>/dev/null || true
  fi
  return 0
}

# codex_bridge_find_claude -> prints the claude binary path, or nothing.
codex_bridge_find_claude() {
  if [[ -n "${CLAUDE_BIN:-}" && -x "${CLAUDE_BIN}" ]]; then printf '%s\n' "$CLAUDE_BIN"; return 0; fi
  if command -v claude >/dev/null 2>&1; then command -v claude; return 0; fi
  local bundled
  bundled=$(ls -d "$HOME/Library/Application Support/Claude/claude-code/"*/*/claude.app/Contents/MacOS/claude 2>/dev/null \
    | sort -V | tail -1 || true)
  if [[ -n $bundled && -x $bundled ]]; then printf '%s\n' "$bundled"; return 0; fi
  return 0
}

# codex_bridge_claude_model <lane>   lane: impl|default|review|high
codex_bridge_claude_model() {
  if [[ -n "${CLAUDE_FALLBACK_MODEL:-}" ]]; then printf '%s\n' "$CLAUDE_FALLBACK_MODEL"; return 0; fi
  case "${1:-default}" in
    review|high) printf '%s\n' "$CODEX_BRIDGE_OPUS" ;;
    *)           printf '%s\n' "$CODEX_BRIDGE_SONNET" ;;
  esac
}

# codex_bridge_permission_mode <codex-sandbox>
codex_bridge_permission_mode() {
  case "${1:-}" in
    read-only)          printf 'plan\n' ;;
    danger-full-access) if [ "${CODEX_BRIDGE_ALLOW_BYPASS:-0}" = 1 ]; then printf 'bypassPermissions\n'; else printf 'acceptEdits\n'; fi ;;  # capped by default; set CODEX_BRIDGE_ALLOW_BYPASS=1 to allow full access
    *)                  printf 'acceptEdits\n' ;;
  esac
}

# codex_bridge_effort <codex-effort>  -> claude --effort value (empty = omit)
codex_bridge_effort() {
  case "${1:-}" in
    minimal|low) printf 'low\n' ;;
    medium)      printf 'medium\n' ;;
    high)        printf 'high\n' ;;
    xhigh)       printf 'xhigh\n' ;;
    *)           printf '\n' ;;
  esac
}

# codex_bridge_note <reason> <model>  — the one stderr line callers print.
codex_bridge_note() {
  printf 'codex-bridge: falling back to claude -p (%s) — %s\n' "$2" "$1" >&2
}
