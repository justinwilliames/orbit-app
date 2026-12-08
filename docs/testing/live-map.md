# Live map

The expanded module uses one native Canvas; compact mode presents a native list.
Both use the same membership from LiveSessions: mid-turn sessions, turns completed
within five minutes, and sessions owning live agents or background jobs. Process
evidence is required; children can use their parent's process. The Orchestrator
seat stays visible for its entire process lifetime, including between turns.
Other idle, waiting, finished, retired, archived and excluded rows stay hidden.
Inbox attention remains in Needs you. Pulsar is always centred, labelled Idle
when no work is active. There is no historical map mode or activity index.

Membership changes reconcile stable node identities and positions. Arrivals and
departures crossfade independently over 400 ms, also with Reduce Motion. Only the
fade interval schedules animation ticks; settled maps return to minute ticks.
Failed or empty reads retain the last graph and show a small stale hint after ten
seconds. Valid snapshots containing idle sessions still remove expired work.

Each sub-agent instance has its own node and first-line task label. Same-category
siblings fan together; more than six collapse into a named count, expandable by
click (or keyboard activation). Codex CLI descendants attach to the nearest
session ancestor through the OS process tree, retaining their own identity and
first prompt line. Task kind supplies their cast category. Probe/service processes
are excluded. Argv data is bounded and stays local.

`LiveMapScene.presentation` prepares geometry and straight border-to-border links
only. Drawing, hit testing and inline details cannot invoke the router.
`LiveMapRoutes` requests immutable numeric layouts from `LiveMapRouteCache`, an
actor running outside the main thread. Layout equality/hash includes displayed
nodes and positions, obstacles, clearance, viewport size and zoom bucket. Eight
layouts are retained. Repeated body evaluations and panning reuse the paths.
Cancelled requests cannot publish outdated paths; a changed layout draws straight
links while its routes are pending.

Routing shares a 4 ms deadline across the whole layout, with a 0.5 ms ceiling per
route. Bounding boxes reject distant obstacles before exact segment intersection.
At most 32 intersecting obstacles are considered. Dense, blocked or expired routes
fall back to straight links. There is no visibility-graph search.

The five-minute completed-turn grace expires even without a new disk write. Map portraits stay static; speech animates only in the Agents module.
Age labels update once per minute. Two-finger trackpad scroll pans in the same
direction as a native flipped scroll document, honoring the system preference.
Pinch zooms; mouse wheel and Command/Option-scroll zoom around the pointer with
wheel up zooming in. Native pan, zoom, search,
inline details and the compact list remain available.

Compact and manually opened list rows use the same filtered membership as the
canvas and open their session directly. They never select a floating detail.
Switching into either list mode, hiding the module or changing to compact size
clears selection. Search focuses a match; it does not open details. Graph details
require a click or Enter, include a close button, and dismiss on Escape or a click
outside (including another module), window focus loss or app deactivation.
They are inline, bounded by the module below
its controls/banner, with an internally scrolling status area. No popover window
or hover detail is created.

`RelativeAge` is shared by session rows, map cards/details/list, the inbox and
workload ages: just now below 60 seconds, whole minutes below an hour, whole hours
below 48 hours (including 38h), then whole days. Future timestamps clamp to just
now. The count chip is one line, truncates at the tail, and exposes its full label
on hover and to accessibility. The compact footer reserves its intrinsic height;
its freshness line also truncates with full hover text.

## Verification

Use two jobs for Swift builds and tests:

```sh
swift test --build-system native --disable-sandbox --jobs 2
swift build -c release --build-system native --disable-sandbox --jobs 2 \
  -Xswiftc -Xfrontend -Xswiftc -warn-long-expression-type-checking=300
```

`LiveMapTests` covers active membership and injected-clock expiry, a first work
signal after one reader refresh, cache reuse, budget/cap fallbacks, geometry,
input and the rendered absence of inactive rows and historical controls.
Scroll regressions cover delivered precise deltas with both inversion flags,
flipped NSScrollView document displacement, wheel and Command/Option-scroll
pointer anchors, both wheel directions and pinch. Direct native wheel dispatch
also compares NSScrollView movement when a WindowServer-backed test window is
available; restricted runners skip that dispatch case and still run the document
geometry comparison. VoiceHotfixTests feeds external daemon settings events to
the installed toolbar host, and verifies in-module speaking/lip sync versus
minimised, hidden, removed and collapsed module states, with no new window and
an uninterrupted playback clock. The audio-start event is synthetic, so these
tests do not require a physical audio output device. Set
`PULSAR_UI_SNAPSHOTS` to a temporary directory for the isolated UI/counter test.
The injected routing counter verifies repeated body evaluation does not reroute
and that routing never executes on the main thread.

`MainWindowPerformanceTests.testMapAtInstalledScale` creates 830 public desktop
records on disk, 30 synthetic live processes and 50 working sub-agents. It opens
the shipping map in a 1440 × 900 OffscreenTestWindow, refreshes the real reader,
measures main-thread CPU during ten seconds of live updates, and measures 120 pan
frames, including main-thread layout/display servicing. A full-window bitmap is
exported after each serviced frame and its separate p95 is also reported. It
asserts CPU below 5% and frame-servicing p95 below 16.7 ms. Set
`PULSAR_MAP_PERF_REPORT` to save its numerical report. CPU frame timings do not
measure GPU/compositor execution or physical display scan-out. Synchronous
full-window bitmap export includes unchanged native controls and is not the frame
servicing gate.

`UISnapshotHarness.testMapHotfixProof` captures the shipping map at 1440 × 900 in
light and dark. Set `PULSAR_UI_SNAPSHOTS` for isolation and
`PULSAR_MAP_HOTFIX_PROOF` to the destination directory. All captures use public
fixtures and OffscreenTestWindow; they never cover the user's desktop. Run the
same fixture on the original sources for a true before capture.

The existing map fixture and zoom capture matrix remain available through
`scripts/ui-snapshots.sh`. Integration checks are `scripts/run-tests.sh` and
`scripts/test-integration-parity.sh`. No installation or commit is part of testing.

## Compact regression proof

`LiveMapTests` also checks relative-age boundaries (60s, 1h, 48h and 34d), shared
session/inbox output, detail placement at module edges with a reader banner,
close/Escape/inside/outside clicks, mode changes, compact session opening,
wall-clock expiry, and count-chip bounds/help at 100, 260 and 530pt.
Use `PULSAR_UI_SNAPSHOTS` for the isolated rendered tests. All waits use SafeSleep.

`UISnapshotHarness.testCompactMapHotfixProof` captures the actual compact view in
light/dark at 530 × 320 (the reported column width) and 260 × 320. Set
`PULSAR_COMPACT_MAP_PROOF` to the output directory as well as
`PULSAR_UI_SNAPSHOTS`. The public fixture supplies 31 active sessions, two working
in-process sub-agents, four old waiting rows at 48800/2561/2303/1379 minutes, an
expired working row and an idle row. Only active membership is rendered. All
windows are transparent OffscreenTestWindow; no installed app is launched.
