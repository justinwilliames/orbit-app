#!/bin/bash
# Proves the daemon's auth gate fails CLOSED when no token can be created.
# Quits Pulsar, relaunches the installed binary with its token directory pointed at a
# path that can't exist, calls a protected route without a token, then restores the app.
# PASS = 401. FAIL = anything else (200 means the gate is open).
set -u
APP="${PULSAR_APP:-/Applications/Orbit.app}"
PORT="${SPEAK_PORT:-7865}"
osascript -e 'tell application id "team.yourorbit.Pulsar" to quit' >/dev/null 2>&1; sleep 2
pkill -f "$APP/Contents/MacOS/Pulsar" 2>/dev/null; sleep 1
PULSAR_AUTH_DIR=/dev/null/pulsar-auth-probe "$APP/Contents/MacOS/Pulsar" >/dev/null 2>&1 &
PID=$!
for _ in $(seq 1 30); do curl -s -m 1 "127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.5; done
CODE=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "127.0.0.1:$PORT/history")
# Pulsar stops its HTTP server on SIGTERM but stays alive, so escalate; otherwise
# `open -a` re-activates the probe instance (still pointed at the bad token dir).
kill "$PID" 2>/dev/null
for _ in $(seq 1 20); do kill -0 "$PID" 2>/dev/null || break; sleep 0.25; done
kill -9 "$PID" 2>/dev/null
for _ in $(seq 1 20); do kill -0 "$PID" 2>/dev/null || break; sleep 0.25; done
open -a "$APP"
for _ in $(seq 1 40); do curl -s -m 1 "127.0.0.1:$PORT/health" >/dev/null && break; sleep 0.5; done
if [ "$CODE" = "401" ]; then echo "PASS: /history without a token -> $CODE (fails closed)"; exit 0; fi
echo "FAIL: /history without a token -> $CODE (expected 401)"; exit 1
