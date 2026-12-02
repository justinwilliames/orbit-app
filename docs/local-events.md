# Local event diagnostics

Pulsar writes local JSONL diagnostics to `~/Library/Application Support/Pulsar/events.jsonl`
and mirrors the sanitized records to unified logging (`team.yourorbit.Pulsar`, category
`events`). No exporter or remote collector is installed. `ts` is Unix seconds; `build`
is the app's bundled Git SHA, or the build plugin's SHA for direct SwiftPM builds.
`name`, `surface`, `target` and `props` describe metadata, never conversation contents.
An event describes an observation; an `action` means activation, not successful completion.

The utility writer batches after 200 ms. Its backlog is capped at 512 records, with a
counted `events.dropped` report if producers outrun it. Files are capped at 8 MiB per
UTC day. Once the daily cap is reached new records are discarded, with a unified-log
notice. UTC daily archives use `events-YYYY-MM-DD.jsonl`; the current day plus the
previous 13 days are retained (at most 112 MiB). Rotation and retention run on the
first batch of a new day, including after a restart. File permissions are 0600 and
new directories 0700. The app's existing single-instance guard owns the writer.

Setup installs `~/.local/bin/pulsar-events` beside `pulsar-spawn`. Examples:

```sh
pulsar-events tail -n 50
pulsar-events query --since '2026-12-02T03:00:00Z' --name 'map.*' --surface map --json
pulsar-events query --since 1796173200 --name 'action'
```

`tail` prints the most recent records and exits. `query` streams current and rotated
files, ignoring incomplete/malformed lines. Times accept Unix seconds or ISO-8601;
ISO values without an offset use the Mac's local timezone. `--json` emits JSONL;
the default query output is readable text. `-n` is bounded to 0…10,000.

App-owned SwiftUI buttons use `EventButton` and explicit immutable action IDs.
Choose a new descriptive literal when adding an action; do not renumber existing
IDs. Its activation closure handles mouse, accessibility and keyboard paths once.
Set `.eventTarget(id)` on dynamic rows; hosted modules supply their module ID as
the fallback. AppKit controls and menu selectors pass through one `sendAction`
bridge; SwiftUI targets are excluded there to avoid duplicates. Native IDs contain
the target class and selector; module menu routes provide the target ID.

Operation events cover settings before/after, cookie-presence transitions per web
store, module visibility and moves, downloads, speech, voice, spawn processing,
Needs-you membership, integration/model installs and Sparkle updates. Account
email is read only from dedicated account-email elements; it is null when the page
exposes none. Cookie values, authentication responses and whole page text are
never read into diagnostics. Download records contain only panel, MIME, byte size
and success; they contain neither URL nor filename. Shell tools also spool small metadata records to `~/.claude/pulsar/events-pending`
when the app is unavailable. The CLI includes pending records; the app imports
and mirrors them on launch and its 15 s diagnostic cadence, preserving occurrence
times. The spool is capped at 512 records. `origin: cli` distinguishes CLI actions
from the app observing persisted state or processing a queued request. The existing
launcher audit journal is preserved.

`map.filter` lists up to 24 included session ids and counts mutually exclusive first exclusion reasons for each refresh;
`map.render` and wheel `map.scroll` are sampled to at most once per second.
Wheel records use the actual event's inversion and precise-delta flags. Drag pans
and pinch zooms have separate sampled `map.pan`/`map.zoom` events because those
NSEvent types have no wheel flags.

Props have a total traversal budget, bounded nesting/arrays/keys, and strings
truncated to 256 characters. Sensitive keys (including token, secret, cookie,
password and authorization), conversation payloads and download paths are
redacted before retention or mirroring. Keep event producers to explicit small
metadata dictionaries. Do not pass arbitrary request bodies or errors as props.
Settings record scalar preferences; free-form defaults are withheld.

Before AppKit launches its scenes, Pulsar installs both an uncaught exception
handler and a bridge around AppKit's caught-exception reporting, and enables
`NSApplicationCrashOnExceptions`. Name, reason, complete call-stack symbols,
build commit and cached front-window/module IDs are synchronously written and
fsynced to `~/.claude/pulsar/crashes/<timestamp>-exception.json` before the trap.
The next launch imports it into the event stream once. These local crash files
retain the exception reason and stack for diagnosis; do not attach them publicly
without reviewing them. Existing `.ips` collection remains enabled.

Launch-to-listener-health uses the process creation time, including initialization
before the delegate callback. The watchdog samples the main stack once per stall
over two seconds. A separate self-only vitals reader runs every 15 seconds even
with windows closed; sustained (>60 s) CPU above 2% or footprint above 400 MB
produces a threshold event, rearmed after recovery. No process-tree scan is added.

`LocalEventsTests` exercises a real offscreen accessibility button activation,
redaction, daily/restart rotation, retention, size limits, sampling, CLI filtering,
an injected-clock 2.5 s main-thread stall and pending-event import. The producer
budget is mean <100 µs and p95 <1 ms; the background performance harness has a separate event-producer budget test. `scripts/test-events.py` covers CLI filtering across
archives, bounded tail and partial writes and runs in `scripts/run-tests.sh`.
