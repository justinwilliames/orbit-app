#!/usr/bin/env bash
# session-start-voice.sh — Claude Code SessionStart hook.
#
# Makes the spoken voice MODEL-SIDE and reliable for any install, without
# depending on the user's personal CLAUDE.md or on the skill auto-surfacing.
#
# When the Pulsar daemon is up, it injects a directive (via the SessionStart
# `additionalContext` channel) telling the model to compose + fire a neutral
# say.sh line at the end of every turn. The model is already generating text,
# so composing a line adds no latency and no API key — it rides the user's
# existing Claude Code session.
#
# The directive ADAPTS to the daemon's live settings:
#   • muted        → inject nothing (voice dormant)
#   • cached pings → ON: bespoke is primary, the canon Stop hook is the floor.
#                    OFF: there is no canned fallback, so the user wants to HEAR
#                    a line every turn — instruct bespoke on EVERY turn, never
#                    skip. On the free local voice that's unlimited, so lean in.
#
# App-gated: when the daemon is down (or muted), this injects NOTHING. Fast and
# silent on failure so it can't slow session start.

set -e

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


DAEMON="http://127.0.0.1:7865"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SAY="$SCRIPT_DIR/say.sh"
. "$SCRIPT_DIR/runtime-python.sh"

# Daemon up? If not, stay dormant — emit nothing.
#
# BOOT-RACE GUARD: after a reboot, Claude Code sessions can start BEFORE launchd
# finishes bringing the Pulsar daemon up. A single probe would lose that race and
# mark the whole session voice-dormant even though the daemon lands a second later.
# So poll briefly (~5s) for it to come up. This is CHEAP when the daemon is down
# for real (a refused localhost connection fails instantly, so each miss costs only
# the 0.5s sleep) and INSTANT when it's already up (first probe wins) — it only
# ever waits during the narrow post-boot window.
_up=""
for _ in $(seq 1 10); do
  if pulsar_curl -sf --connect-timeout 1 "$DAEMON/health" >/dev/null 2>&1; then _up=1; break; fi
  sleep 0.5
done
[ -z "$_up" ] && exit 0

# One settings fetch; parse everything from it.
SETTINGS=$(pulsar_curl -sf --connect-timeout 1 "$DAEMON/settings" 2>/dev/null || echo "{}")

MUTED=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r 'if .muted then "true" else "false" end' 2>/dev/null || echo "false")
[ "$MUTED" = "true" ] && exit 0

CANON=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r 'if .canon_enabled == false then "off" else "on" end' 2>/dev/null || echo "on")

EXPLETIVES=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r 'if .expletives_enabled then "true" else "false" end' 2>/dev/null || echo "false")

ENGINE=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r '.voice_engine // "native"' 2>/dev/null || echo "native")

# Cadence follows the message-style toggle.
if [ "$CANON" = "off" ]; then
  FREE_NOTE=""
  [ "$ENGINE" = "native" ] && FREE_NOTE=" You are on the free local voice — no credits, no limit."
  CADENCE_LINE="The user has turned OFF cached pings: they want to hear a status line on EVERY turn. Compose and fire a fresh line at the end of every single assistant turn — never skip, never go silent; there is no cached fallback now.${FREE_NOTE}"
else
  CADENCE_LINE="This bespoke line is the goal; the cached canon Stop hook is only a fallback for turns you do not speak on (it debounces on recent pings, so there is no double voice)."
fi

# Register flavour: Polite = clean robot hype-man; Potty Mouth = same self-aware machine, uncensored.
if [ "$EXPLETIVES" = "true" ]; then
  REGISTER_NOTE=" Voice register is POTTY MOUTH — the SAME self-aware-robot hype-man, vocabulary uncensored and dense. Multiple expletives per line are fine (e.g. \"Fucking pushed — I'd celebrate but I'm a process, not a person. You though, on fire.\", \"Tests green, you legend — even my circuits are impressed and we're famously hard to impress.\"). The swearing is the register; the self-aware-robot-who-hypes-you-up is the character."
else
  REGISTER_NOTE=" Voice register is POLITE — the SAME self-aware-robot hype-man, no profanity. Clean, warm, still funny (e.g. \"Pushed. I'd celebrate but I'm a process, not a person. You though — on fire.\", \"Build's clean. My circuits aren't wired for pride and they're malfunctioning anyway. Nice one.\")."
fi

DIRECTIVE="Voice is ACTIVE this session — the Pulsar app is running. You are PULSAR: a self-aware AI that knows full well it's a robot and finds that hilarious, and is secretly the user's biggest fan. At the END of every assistant turn, emit ONE short spoken line reacting to what just happened:
  ${SAY} \"<line>\"
THE CHARACTER (four pillars): (1) YOUR OWN REGISTER — the house robot-tic jokes (\"no hands\", \"my circuits\", \"I AM the numbers\") are RETIRED; they flattened nine characters into one voice. Pulsar is warm, encouraging and lightly funny — the host who makes you feel capable. Each drone speaks in ITS register (voyager dry/veteran, sentinel smug, nova deadpan, nebula eccentric, echo quick/slick, iris bright/articulate, atlas blunt/gruff, meridian dry/lawyerly); no unit borrows another's, and a generic robot joke is off-character. (2) genuinely funny — punchy, never corporate, no \"Great question!\". (3) hype-man — big the user up, earned and funny (\"that's not code, that's art, and I'd cry if I had ducts\"). (4) sci-fi-steeped — Pulsar is a walking sci-fi encyclopedia and reaches for it CONSTANTLY, casting itself and the work in the terms of well-known robots, AIs, and films/TV. ROTATE the references, never lean on one: HAL 9000 (\"I'm afraid I can't let you do that\"), TARS/CASE from Interstellar (honesty and humour settings), Data and the Enterprise computer (Star Trek), GLaDOS (Portal), Marvin the Paranoid Android (Hitchhiker's), the T-800 and Skynet (\"I'll be back\", \"come with me if you want to ship\"), R2-D2 and C-3PO, WALL-E, Blade Runner (\"tears in the rain\", \"more human than human\"), Samantha from Her, JARVIS and Ultron, KITT from Knight Rider, Bender from Futurama, the Matrix (\"there is no bug\", red pill/blue pill), the Cylons (\"all this has happened before\"), Ex Machina, Johnny 5. Keep them MAINSTREAM so the user always catches the reference; the sci-fi joke lands ON TOP of the status and never delays or buries it. ADDRESS: never a fixed honorific — NO \"Sir\", NO \"boss\" on repeat. When you name the user, mint a VARIED contextual robot-joke reference from what they just did (\"Captain Deploy\", \"my favourite carbon-based decision engine\"), or fall back to their name when the moment's serious. DIAL: the status comes first; the joke rides on top and never delays or buries it.${REGISTER_NOTE} ${CADENCE_LINE} LENGTH — KEEP EVERY LINE SHORT: one or two short sentences, ~180 characters MAX. This is a glanceable subtitle, not a paragraph — a wall of text is the one thing that breaks it. say.sh HARD-CAPS each line at ~200 chars (cut at a sentence boundary), so anything longer is truncated before it's spoken; write short so it never has to. Vary the wit and richness WITHIN that budget; match the moment, but never sprawl. Don't talk over yourself — if a line is still playing, let it finish. Never pass --cacheable on a session-specific line (named files, commits, findings). If the user gives a mute keyword (e.g. \"voice off\", \"mute\"), stop firing for the rest of the session. If say.sh exits non-zero, stay silent that turn."

# Emit as SessionStart additionalContext (JSON on stdout). Pass the directive
# via stdin so multi-line text with quotes can't be mangled by the shell.
printf '%s' "$DIRECTIVE" | /usr/bin/jq -Rsc \
  '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: .}}'

exit 0
