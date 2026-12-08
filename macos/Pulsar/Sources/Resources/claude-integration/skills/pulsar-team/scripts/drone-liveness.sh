#!/usr/bin/env bash
# drone-liveness.sh — mechanical stall detector for spawned drones/sub-agents.
#
# A backgrounded agent can HANG without ever emitting a completion event, so
# "no notification" != "still working". This distinguishes live / done / stalled
# from two observable signals: (1) transcript-file mtime staleness (a live agent's
# transcript keeps growing; a hung one goes flat) and (2) expected-output-file
# existence (the real completion proof — the drone's R1-<name>.md, not a notice).
#
# Usage:
#   drone-liveness.sh <tasks_dir> <stall_seconds> <manifest_file> [wave_start_epoch]
#   wave_start_epoch (optional, seconds since 1970, e.g. $(date +%s) taken just before
#     the wave spawns): an expected-output file older than this does NOT count as done,
#     and a drone with no transcript once the stall window has passed since the wave
#     start reports "STALLED (never started)". Without it, the old behaviour applies.
#   manifest lines:  <agentId>|<label>|<expected_output_path>
#     - expected_output_path may be empty (then completion = agent stopped, not file)
#
# Exit code: 0 if none stalled, 2 if one or more STALLED (so a caller can gate on it).
#
# Poll this on a loop (~every 180s) after each parallel wave until every agent is
# done-or-stalled, with a hard cutoff (pulsar-team default: 10 min stall -> escalate).
set -uo pipefail

TASKS_DIR="${1:?tasks_dir required (dir holding <agentId>.output transcripts)}"
STALL="${2:?stall_seconds required (e.g. 180)}"
MANIFEST="${3:?manifest_file required}"
WAVE_START="${4:-}"
if [ -n "$WAVE_START" ] && ! [[ "$WAVE_START" =~ ^[0-9]+$ ]]; then
  echo "drone-liveness: wave_start_epoch must be whole seconds since 1970, got '$WAVE_START'" >&2
  exit 64
fi
NOW=$(date +%s)
stalled=0

printf "%-20s %-8s %-10s %s\n" "DRONE" "OUTPUT" "IDLE" "STATUS"
printf "%-20s %-8s %-10s %s\n" "-----" "------" "----" "------"

while IFS='|' read -r id label out; do
  [ -z "${id:-}" ] && continue
  [[ "$id" =~ ^# ]] && continue
  tp="$TASKS_DIR/$id.output"
  # transcript idle time
  # -L follows the symlink: the tasks dir holds LINKS to the transcripts, and a link's own
  # mtime never moves, which reported a live drone as STALLED (8 Sep 2026).
  if [ -f "$tp" ]; then idle=$(( NOW - $(stat -L -f %m "$tp" 2>/dev/null || stat -L -c %Y "$tp") )); else idle=-1; fi
  # output-file completion proof (>200B = real content, not a stub)
  osize=0; [ -n "${out:-}" ] && [ -f "$out" ] && osize=$(wc -c < "$out" | tr -d ' ')
  # With a wave start, a file last written before the wave began is leftover, not proof.
  stale=0
  if [ -n "$WAVE_START" ] && [ "$osize" -gt 0 ]; then
    omtime=$(stat -L -f %m "$out" 2>/dev/null || stat -L -c %Y "$out")
    [ "$omtime" -lt "$WAVE_START" ] && { stale=1; osize=0; }
  fi
  if [ -n "${out:-}" ] && [ "$osize" -gt 200 ]; then
    ostate="yes"; status="✅ done"
  elif [ "$idle" -lt 0 ] && [ -n "$WAVE_START" ] && [ $(( NOW - WAVE_START )) -gt "$STALL" ]; then
    ostate="-"; [ "$stale" -eq 1 ] && ostate="stale"
    status="🔴 STALLED (never started)"; stalled=$((stalled+1))
  elif [ "$idle" -lt 0 ]; then
    ostate="-"; [ "$stale" -eq 1 ] && ostate="stale"
    status="⏳ no-transcript-yet"
  elif [ "$idle" -gt "$STALL" ]; then
    ostate="no"; [ "$stale" -eq 1 ] && ostate="stale"
    status="🔴 STALLED (${idle}s idle, no output)"; stalled=$((stalled+1))
  else
    ostate="no"; [ "$stale" -eq 1 ] && ostate="stale"
    status="🟢 live"
  fi
  printf "%-20s %-8s %-10s %s\n" "${label:-$id}" "$ostate" "${idle}s" "$status"
done < "$MANIFEST"

echo ""
if [ "$stalled" -gt 0 ]; then echo "⚠️  $stalled drone(s) STALLED — escalate/re-spawn, do not report as running."; exit 2; fi
echo "no stalls."
exit 0
