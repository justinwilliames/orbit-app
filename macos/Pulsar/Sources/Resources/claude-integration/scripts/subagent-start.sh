#!/usr/bin/env bash
# subagent-start.sh — Pulsar plumbing. Fires when Claude Code spawns a
# sub-agent (SubagentStart hook). Categorises the sub-agent into one of
# Pulsar's drone types and tells the app to show it as an in-flight drone
# orbiting Pulsar.
#
# It does NOT speak a canned acceptance line — agents self-announce their real
# task bespoke (handled by how they're spawned), so a generic "<Name> here…"
# would just double up. This hook registers drone PRESENCE, and tells the
# sub-agent when to speak.
#
# VOICE DIRECTIVE: sub-agents never see SessionStart hooks, so before this they
# only spoke when the spawning brief happened to carry a say.sh line (measured
# 10 Dec 2026: 26 of 121 sub-agents in a day had one, and the other 95 made 8
# say.sh calls between them). When the app is up, not muted, and the voice scope
# lets this session speak, the hook returns a short directive as SubagentStart
# additionalContext: speak on accept, at real milestones, and on finish.
#
# HOW THE CATEGORY IS RESOLVED (verified live 2026-07-21):
# The hook payload carries NO task text — only {session_id, transcript_path,
# cwd, prompt_id, agent_id, agent_type, hook_event_name}. But Claude Code
# writes per-agent files under the parent session dir:
#   <transcript_path minus .jsonl>/subagents/agent-<id>.meta.json  (description;
#     lands ~1s after the hook fires)
#   <transcript_path minus .jsonl>/subagents/agent-<id>.jsonl      (full prompt
#     as the first user entry; can lag the hook by many seconds)
# So: register FAST with the best category knowable now (agent_type map +
# whatever text is already on disk), then — if that resolved generic — hand off
# to a DETACHED background upgrader (--upgrade mode, below) that polls the
# files for a few seconds and re-registers when the real text lands. The daemon
# upgrades a generic (atlas/unknown) category on re-register and never demotes
# a specific one, so the upgrade path is idempotent and safe.
# Best-effort + silent: if the app is down or anything fails, exit 0.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PULSAR_CAST_FILE="$SCRIPT_DIR/../cast.json"
if [ ! -f "$PULSAR_CAST_FILE" ]; then
  PULSAR_CAST_FILE="$SCRIPT_DIR/../macos/Pulsar/Sources/Resources/cast.json"
fi
export PULSAR_CAST_FILE
. "$SCRIPT_DIR/runtime-python.sh"
. "$SCRIPT_DIR/session-ref.sh"

# --- Pulsar daemon auth ------------------------------------------------------
# The app mints a random token into ~/.pulsar/daemon-token (0600) when it starts
# and requires it in the X-Pulsar-Token header on every route except GET /health.
# GRACEFUL FIRST RUN: if the file is absent (app never launched yet) we send NO
# header at all — the daemon only enforces once it has a token, so a token-less
# client still works in that window instead of hard-failing with 401.
PULSAR_TOKEN_FILE="${PULSAR_TOKEN_FILE:-$HOME/.pulsar/daemon-token}"
PULSAR_TOKEN=""
if [ -r "$PULSAR_TOKEN_FILE" ]; then
  PULSAR_TOKEN="$(tr -d '\r\n' < "$PULSAR_TOKEN_FILE" 2>/dev/null || echo "")"
fi
pulsar_curl() {
  if [ -n "$PULSAR_TOKEN" ]; then
    curl -H "X-Pulsar-Token: $PULSAR_TOKEN" "$@"
  else
    curl "$@"
  fi
}
# ----------------------------------------------------------------------------


SPEAK_PORT="${SPEAK_PORT:-7865}"
DAEMON="http://127.0.0.1:$SPEAK_PORT"

# Categorise a payload (JSON passed as $1) → {agent_id, category[, session_id]}.
# UP_AGENT_ID / UP_SESSION_ID / UP_TP env vars override the payload fields —
# that is how --upgrade mode reuses this single categorisation path.
categorise() {
  if ! pulsar_has_python; then
    printf '%s' "$1" | /usr/bin/jq -c --slurpfile table "$PULSAR_CAST_FILE" --arg fallback "$(uuidgen 2>/dev/null || true)" '
      . as $d | $table[0].drones as $cast
      | ([.description, .prompt, .task, .message] | map(select(type == "string")) | join(" ") | ascii_downcase) as $text
      | ((.agent_type // .agentType // .subagent_type // "general-purpose") | ascii_downcase) as $type
      | ($cast | keys | join("|")) as $names
      | (if $text | test("(^|[^a-z])(" + $names + ")([^a-z]|$)")
         then ($text | capture("(^|.*[^a-z])(?<drone>" + $names + ")([^a-z].*|$)").drone)
         else ([$cast | to_entries[] | select((.value.agentTypes + .value.areas) | index($type)) | .key][0] // "atlas") end) as $category
      | {agent_id: (.agent_id // .agentId // $fallback), category: $category}
        + (if (.session_id // .sessionId // "") == "" then {}
           else {session_id: (.session_id // .sessionId)} end)' 2>/dev/null || true
    return 0
  fi
  printf '%s' "$1" | AGENT_ID_FALLBACK="$(uuidgen 2>/dev/null || true)" python3 -c '
import json, os, re, sys, time

try:
    d = json.load(sys.stdin)
except Exception:
    d = {}

# agent_id: prefer the real per-agent id. NEVER fall back to session_id — two
# sibling sub-agents share one session_id, so that fallback would collapse them
# onto a single drone (one Stop then clears BOTH). A generated uuid keeps every
# agent distinct even in the (unobserved) case where agent_id is missing.
agent_id = str(os.environ.get("UP_AGENT_ID") or d.get("agent_id") or d.get("agentId") or os.environ.get("AGENT_ID_FALLBACK") or "").strip()
# session_id is captured SEPARATELY (not as an agent_id fallback) so the daemon
# can session-scope claim-on-speak promotion.
session_id = str(os.environ.get("UP_SESSION_ID") or d.get("session_id") or d.get("sessionId") or "").strip()
agent_type = str(d.get("agent_type") or d.get("agentType") or d.get("subagent_type") or "general-purpose").strip().lower()

# Recover the per-agent task text from the meta + transcript files (see header).
# Inline attempts are FAST (files usually lag the hook); the background
# --upgrade pass carries the real wait.
task_text = ""
tp = str(os.environ.get("UP_TP") or d.get("transcript_path") or "")
if agent_id and tp.endswith(".jsonl"):
    base = tp[:-6]
    meta_p = os.path.join(base, "subagents", "agent-" + agent_id + ".meta.json")
    jl_p = os.path.join(base, "subagents", "agent-" + agent_id + ".jsonl")
    for _attempt in range(2):
        got = False
        try:
            with open(meta_p) as f:
                m = json.load(f)
            task_text += " " + str(m.get("description") or "")
            if not agent_type:
                agent_type = str(m.get("agentType") or "").strip().lower()
            got = True
        except Exception:
            pass
        try:
            with open(jl_p) as f:
                e = json.loads(f.readline())
            c = e.get("message", {}).get("content", "")
            if isinstance(c, list):
                c = " ".join(str(x.get("text", "")) if isinstance(x, dict) else str(x) for x in c)
            task_text += " " + str(c)[:4000]
            got = True
        except Exception:
            pass
        if got:
            break
        time.sleep(0.15)

# Legacy payload text fields (absent today; kept in case the platform adds them).
for k in ("description", "prompt", "task", "message"):
    v = d.get(k)
    if isinstance(v, str) and v:
        task_text += " " + v
prompt = task_text.lower()

# All TEN drones. This was the original eight and silently failed to categorise
# the two added since: `vector` (the Product Manager seat) and `pulsar` (who
# became a spawnable category with a real DroneRegistry entry). A spawn whose
# category does not match here falls through uncategorised — no drone head, no
# voice, and nothing reports it.

# Static agent_type -> drone map. Keys cover the named agent types plus their
# canonical roles, so "Explore"/"explorer", "review"/"reviewer", etc. all land.
with open(os.environ["PULSAR_CAST_FILE"]) as f:
    cast = json.load(f)["drones"]
CAST = "|".join(map(re.escape, cast))
TYPE_MAP = {key: name for name, d in cast.items() for key in d["agentTypes"] + d["areas"]}

# Whole-word matching, the same rule as DroneRegistry.matches in the app: "art"
# never matches "start", "pm" never matches "npm". A trailing "*" makes the last
# word a stem ("analys*" matches "analyse"). Several words match in a row.
def words(text):
    return re.findall(r"[^\W_]+", text.lower())

def term_hits(term, ws):
    stem = term.endswith("*")
    parts = words(term[:-1] if stem else term)
    if not parts or len(ws) < len(parts):
        return False
    for i in range(len(ws) - len(parts) + 1):
        if all(ws[i + j] == p or (stem and j == len(parts) - 1 and ws[i + j].startswith(p))
               for j, p in enumerate(parts)):
            return True
    return False

# "Email copy" is writing and lifecycle work at once: the verb decides.
CHANNELS = ["email*", "sms", "canvas*", "braze", "hubspot", "segment*", "journey*", "nurtur*"]
WRITING_VERBS = ["writ*", "rewrit*", "draft*", "copywrit*", "proofread*"]
LIFECYCLE_VERBS = ["build*", "audit*"]

def best_by_terms(text):
    # Score = terms matched (areas + agentTypes + keywords). Ties: the longest
    # matched term, then the lower routingPriority number, then the name.
    ws = words(text)
    channel = any(term_hits(t, ws) for t in CHANNELS)
    writing = any(term_hits(t, ws) for t in WRITING_VERBS)
    lifecycle = any(term_hits(t, ws) for t in LIFECYCLE_VERBS)
    ranked = []
    for name, d in cast.items():
        if name == "pulsar":
            continue
        hits = [t for t in d["areas"] + d["agentTypes"] + d["keywords"] if term_hits(t, ws)]
        score = len(hits)
        if channel and name == "echo" and writing:
            score += 3
        if channel and name == "iris" and lifecycle and not writing:
            score += 3
        specificity = max((len(t.rstrip("*")) for t in hits), default=0)
        ranked.append((-score, -specificity, d["routingPriority"], name))
    ranked.sort()
    return ranked[0][3] if ranked and ranked[0][0] < 0 else ""

GENERALIST_TYPES = {"general-purpose", "general", "generalist", "claude", "plan", "task", ""}

# Priority 1 — the EXPLICIT cast marker in the brief. subagent-brief spawns
# open with "You are <Drone>, the <category> drone ..." and include a say.sh
# line with "--agent <category>". Authorial intent beats every heuristic.
category = ""
m = (re.search(r"\byou are (" + CAST + r")\b", prompt)
     or re.search(r"--agent (" + CAST + r")\b", prompt)
     or re.search(r"\b(" + CAST + r") drone\b", prompt))
if m:
    category = m.group(1)

# Priority 2 — unique bare drone name anywhere in the text ("Voyager race
# re-probe" in a Task description names the character without any marker
# phrase). Only when EXACTLY ONE cast name appears — a brief that mentions
# several drones (an orchestration task) is ambiguous, so skip.
if not category:
    names = set(re.findall(r"\b(" + CAST + r")\b", prompt))
    if len(names) == 1:
        category = names.pop()

# Priority 3 — specific agent_type map (Explore -> voyager etc.).
if not category and agent_type not in GENERALIST_TYPES:
    category = TYPE_MAP.get(agent_type, "")

# Priority 4 — keyword match over the recovered task text.
if not category:
    category = best_by_terms(prompt + " " + ("" if agent_type in GENERALIST_TYPES else agent_type))

# Priority 5 — the explicit fallback when nothing matched and no drone is
# named: atlas for a generic agent type, else "unknown" (the app shows atlas and
# the --upgrade pass keeps looking for task text).
if not category:
    category = "atlas" if agent_type in GENERALIST_TYPES else "unknown"

out = {"agent_id": agent_id, "category": category}
if session_id:
    out["session_id"] = session_id
print(json.dumps(out))
' 2>/dev/null || true
}

post_registration() {
  local body ref
  ref="$(pulsar_session_ref "$1")"
  body=$(printf '%s' "$1" | /usr/bin/jq -c --arg ref "$ref" \
    '. + (if $ref == "" then {} else {session_ref: $ref} end)')
  pulsar_curl -sf --max-time 2 -X POST -H "Content-Type: application/json" \
    -d "$body" "$DAEMON/subagent/start" >/dev/null 2>&1 || true
}

extract() { # $1 = json, $2 = field
  printf '%s' "$1" | /usr/bin/jq -r --arg field "$2" '.[$field] // ""' 2>/dev/null || true
}

# ── Categorise-only mode (tests) ────────────────────────────────────────────
# $0 --categorise < payload.json   prints the category JSON and registers nothing.
if [ "${1:-}" = "--categorise" ]; then
  categorise "$(cat 2>/dev/null || true)"
  exit 0
fi

# ── Background upgrade mode ─────────────────────────────────────────────────
# $0 --upgrade <agent_id> <session_id> <transcript_path>
# Polls the per-agent files until the task text yields a SPECIFIC category,
# then re-registers (the daemon upgrades generic labels in place). Gives up
# quietly after ~8s — claim-on-speak remains the final fallback.
if [ "${1:-}" = "--upgrade" ]; then
  UA="${2:-}"; US="${3:-}"; UT="${4:-}"
  if [ -z "$UA" ] || [ -z "$UT" ]; then exit 0; fi
  for _i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.8
    P=$(UP_AGENT_ID="$UA" UP_SESSION_ID="$US" UP_TP="$UT" categorise '{}')
    C=$(extract "$P" category)
    if [ -n "$C" ] && [ "$C" != "atlas" ] && [ "$C" != "unknown" ]; then
      post_registration "$P"
      exit 0
    fi
  done
  exit 0
fi

# ── Normal hook mode ────────────────────────────────────────────────────────
input=$(cat 2>/dev/null || true)

# Diagnostic: keep the LAST raw hook payload on disk (single file, overwritten
# each spawn) so payload-shape questions get answered by observation.
mkdir -p "$HOME/.pulsar" 2>/dev/null || true
printf '%s' "$input" > "$HOME/.pulsar/last-subagent-payload.json" 2>/dev/null || true

PARSED=$(categorise "$input")
[ -z "$PARSED" ] && exit 0

AGENT_ID=$(extract "$PARSED" agent_id)
[ -z "$AGENT_ID" ] && exit 0

# Register the drone (orbit/swarm presence). NO say.sh call — the agent speaks
# for itself.
post_registration "$PARSED"

# Voice directive for the sub-agent (see header). Printed to stdout as the
# hook's JSON; everything above sends its output elsewhere. Silent when the app
# is down, muted, or the voice scope would drop this session's lines anyway.
emit_voice_directive() {
  local settings muted scope personas expl cat say seat ref note
  settings=$(pulsar_curl -sf --connect-timeout 1 --max-time 1 "$DAEMON/settings" 2>/dev/null) || return 0
  [ -n "$settings" ] || return 0
  muted=$(printf '%s' "$settings" | /usr/bin/jq -r 'if .muted then "true" else "false" end' 2>/dev/null || echo true)
  [ "$muted" = "true" ] && return 0
  scope=$(printf '%s' "$settings" | /usr/bin/jq -r '.voices // "all"' 2>/dev/null || echo all)
  [ "$scope" = "mute" ] && return 0
  if [ "$scope" = "orchestrator" ]; then
    seat="$(/usr/bin/jq -r '.chiefOfStaffSessionId // ""' "$HOME/.claude/command-centre.json" 2>/dev/null || true)"
    seat="${seat#local_}"
    ref="$(pulsar_session_ref "$input")"
    ref="${ref#local_}"
    [ -n "$seat" ] && [ "$seat" != "$ref" ] && return 0
  fi
  personas=$(printf '%s' "$settings" | /usr/bin/jq -r 'if .personas_enabled == false then "false" else "true" end' 2>/dev/null || echo true)
  expl=$(printf '%s' "$settings" | /usr/bin/jq -r 'if .expletives_enabled then "true" else "false" end' 2>/dev/null || echo false)
  cat=$(extract "$PARSED" category)
  case "$cat" in ""|unknown) cat="atlas" ;; esac
  say="$SCRIPT_DIR/say.sh"
  if [ "$personas" = "false" ]; then
    note="Plain role title only: no character voice, jokes or catchphrases."
  elif [ "$expl" = "true" ]; then
    note="Speak in your drone's cast personality (python3 $SCRIPT_DIR/cast-data.py <drone>). Uncensored register allowed."
  else
    note="Speak in your drone's cast personality (python3 $SCRIPT_DIR/cast-data.py <drone>). Polite: no profanity."
  fi
  printf '%s' "[Pulsar voice — sub-agent]
The Pulsar app is running: speak out loud as you work. Run:
  $say --agent $cat \"<line>\"
(use the drone your brief names in place of $cat, if it names one).
Speak: when you accept the task (what you are about to do); at each real milestone or surprise, about every few minutes on long jobs; and when you finish (the headline result).
Each line: fresh, first person, under 200 characters, only facts you observed. No member, client or personal data, no secrets, no seat titles. $note If say.sh fails, carry on." \
    | /usr/bin/jq -Rsc '{hookSpecificOutput: {hookEventName: "SubagentStart", additionalContext: .}}'
}
emit_voice_directive || true

# If the fast pass resolved only a generic label, hand off to the detached
# upgrader — the per-agent task text usually lands within a second or two.
CATEGORY=$(extract "$PARSED" category)
if [ "$CATEGORY" = "atlas" ] || [ "$CATEGORY" = "unknown" ]; then
  SESSION_ID=$(printf '%s' "$input" | /usr/bin/jq -r '.session_id // .sessionId // ""' 2>/dev/null || true)
  TP=$(printf '%s' "$input" | /usr/bin/jq -r '.transcript_path // ""' 2>/dev/null || true)
  if [ -n "$TP" ]; then
    ( nohup "$0" --upgrade "$AGENT_ID" "$SESSION_ID" "$TP" >/dev/null 2>&1 & ) 2>/dev/null || true
  fi
fi
exit 0
