#!/bin/bash
# usage-record.sh — Orbit's usage recorder for Claude Code's status line.
#
# Reads the status-line JSON (stdin, or the file named as $1). When it carries
# rate_limits, writes
#   ~/Library/Application Support/Pulsar/usage/<account>.json
# with only the used percentage and reset time of the five-hour and seven-day
# windows, the account name and when it was seen. Nothing else from the input
# is kept. Silent, and it always exits 0 so it can never break a status line.
#
# Account: CLAUDE_CONFIG_DIR ending in /Pulsar/accounts/<name> is <name>;
# anything else is "default".

{
  JQ=/usr/bin/jq
  [ -x "$JQ" ] || JQ="$(command -v jq)"
  [ -n "$JQ" ] || exit 0

  if [ -n "$1" ]; then input="$(cat "$1" 2>/dev/null)"; else input="$(cat 2>/dev/null)"; fi
  [ -n "$input" ] || exit 0

  account="default"
  cfg="${CLAUDE_CONFIG_DIR%/}"
  case "$cfg" in
    */Pulsar/accounts/*)
      name="${cfg##*/Pulsar/accounts/}"
      if [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]]; then account="$name"; fi
      ;;
  esac

  record="$(printf '%s' "$input" | "$JQ" -c --arg account "$account" --argjson seen "$(date +%s)" '
    def epoch:
      if type == "number" then (if . > 100000000000 then . / 1000 else . end | floor)
      elif type == "string" then
        (if test("^[0-9]+(\\.[0-9]+)?$") then (tonumber | if . > 100000000000 then . / 1000 else . end | floor)
         else (try (capture("^(?<b>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.[0-9]+)?(?<z>Z|[+-][0-9]{2}:?[0-9]{2})?$")
              | ((.b + "Z") | fromdateiso8601) as $t
              | ((.z // "Z") | gsub(":"; "")) as $z
              | if $z == "Z" then $t
                else $t - ((($z[1:3] | tonumber) * 3600 + ($z[3:5] | tonumber) * 60) * (if $z[0:1] == "-" then -1 else 1 end))
                end) catch null)
         end)
      else null end;
    def pct: if type == "number" then . elif type == "string" then (try tonumber catch null) else null end;
    def window: if type == "object" then {used_percentage: (.used_percentage | pct), resets_at: (.resets_at | epoch)} else null end;
    if (.rate_limits | type) == "object" and ((.rate_limits.five_hour | type) == "object" or (.rate_limits.seven_day | type) == "object")
    then {account: $account, five_hour: (.rate_limits.five_hour | window), seven_day: (.rate_limits.seven_day | window), seen_at: $seen}
    else empty end' 2>/dev/null)"
  [ -n "$record" ] || exit 0

  dir="$HOME/Library/Application Support/Pulsar/usage"
  umask 077
  mkdir -p "$dir" 2>/dev/null || exit 0
  chmod 700 "$dir" 2>/dev/null
  tmp="$(mktemp "$dir/.$account.XXXXXX" 2>/dev/null)" || exit 0
  if printf '%s\n' "$record" > "$tmp" && chmod 600 "$tmp"; then
    mv -f "$tmp" "$dir/$account.json" || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
} >/dev/null 2>&1
exit 0
