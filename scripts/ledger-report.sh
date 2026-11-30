#!/bin/sh
set -eu

python3 - "$@" <<'PY'
import datetime as dt
import json
import math
from pathlib import Path
import statistics
import sys

path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / "Library/Application Support/Pulsar/ledger.jsonl"
now = dt.datetime.now().astimezone()
today = now.date()
dates = [today - dt.timedelta(days=i) for i in reversed(range(14))]
counts = {day: [0, 0] for day in dates if day.weekday() < 5}
start = dt.datetime.combine(dates[0], dt.time.min).astimezone().timestamp()
end = now.timestamp()
rows = []
try:
    with path.open() as ledger:
        for line in ledger:
            try:
                row = json.loads(line)
                ts = row.get("ts")
                if isinstance(ts, (int, float)) and math.isfinite(ts) and ts <= end:
                    rows.append(row)
            except (ValueError, AttributeError):
                continue
except FileNotFoundError:
    pass

visible_since = None
seconds = 0.0
for row in sorted(rows, key=lambda row: row["ts"]):
    ts = row["ts"]
    if row.get("kind") == "front" and row.get("cause") == "user" and start <= ts:
        day = dt.datetime.fromtimestamp(ts).date()
        app = row.get("app")
        if day in counts and app in ("claude", "slack"):
            counts[day][app == "slack"] += 1
    is_panel = row.get("kind") == "panel" and row.get("surface") == "slack"
    if row.get("kind") == "launch" or (is_panel and row.get("visible") is False):
        if visible_since is not None:
            seconds += max(0, ts - max(start, visible_since))
            visible_since = None
    elif is_panel and row.get("visible") is True and visible_since is None:
        visible_since = ts
if visible_since is not None:
    seconds += max(0, end - max(start, visible_since))

for day, (claude, slack) in counts.items():
    print(day.isoformat(), claude, slack)
print(f"{statistics.median(sum(pair) for pair in counts.values()):g}")
print(f"{seconds / 60:.2f}")
PY
