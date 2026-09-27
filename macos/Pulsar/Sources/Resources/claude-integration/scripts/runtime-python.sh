#!/usr/bin/env bash
# Select a real Python 3 runtime without triggering macOS's Command Line Tools
# installer. Recent macOS releases leave /usr/bin/python3 as an xcrun shim when
# developer tools are absent, while Codex ships a private runtime in its cache.

if [ -z "${PULSAR_PYTHON3:-}" ]; then
  _pulsar_python_candidates=()
  [ -n "${CODEX_HOME:-}" ] && _pulsar_python_candidates+=("$CODEX_HOME/../.cache/codex-runtimes/codex-primary-runtime/dependencies/python/bin/python3")
  for _pulsar_candidate in \
    "$HOME"/.cache/codex-runtimes/*/dependencies/python/bin/python3 \
    "$HOME"/.local/bin/python3 \
    /opt/homebrew/bin/python3 \
    /usr/local/bin/python3 \
    /usr/bin/python3; do
    _pulsar_python_candidates+=("$_pulsar_candidate")
  done

  for _pulsar_candidate in "${_pulsar_python_candidates[@]}"; do
    if [ -x "$_pulsar_candidate" ] \
      && "$_pulsar_candidate" -c 'import json' >/dev/null 2>&1; then
      PULSAR_PYTHON3="$_pulsar_candidate"
      break
    fi
  done
  unset _pulsar_candidate _pulsar_python_candidates
fi

python3() {
  if [ -z "${PULSAR_PYTHON3:-}" ]; then
    echo "Pulsar needs Python 3 for its integration hooks, but no working runtime was found." >&2
    return 127
  fi
  command "$PULSAR_PYTHON3" "$@"
}

pulsar_has_python() {
  [ -n "${PULSAR_PYTHON3:-}" ]
}
