# Live map review

The Live map module uses one Canvas scene in its compact and expanded hosts.
Membership is the union of RoutingFlowReader's active set and LiveSessions; no routing
hop, sidebar section, family link or status sentence is required. Existing transcript
freshness and duplicate-record discovery are retained.

- Live means under ten minutes, with the reader's explicit running exception. Working
  uses the shared 90-second threshold. Inbox attention resolves to Waiting on you.
- A single Orchestrator face anchors mission sectors. Schema-v2 asks link through
  target session IDs; legacy asks-log missions remain supported. Angular area follows
  member count. Every member is retained, including orphan children and deep trees.
- Layout and connector paths are cached by membership/title/mission identity. Rendering
  culls the viewport. Parent cards are 300 points wide and grow for full titles; children
  use 30-point portraits and 3-point rings on separate parent rings.
- Fit reserves controls, then fills 84% of the available limiting dimension. The zoom
  dock is relative to Fit (0.5–3×). Pan and cursor-centred zoom suspend auto-fit. Fit and
  empty-space double click restore it. The same transform drives drawing and hit tests.
- Tab selects agents, Enter opens one inline detail, Esc dismisses, +/− zoom and Cmd-F
  searches/jumps. Open session is explicit. Accessibility children are semantic elements
  only; agents do not create individual rendered SwiftUI views.
- Today consumes a local metadata JSONL index, incrementally by byte cursor. Replay uses
  binary searches per session. No transcript bodies are retained. The index starts with
  the shared feed's known records and retains subsequent observed activity; it cannot
  reconstruct historical sub-agents already discarded before this version first ran.

## Validation

Run the normal suite from `macos/Pulsar`:

```
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox
```

Then `bash scripts/test-integration-parity.sh` from the repository root.

Native map review (no WebKit helpers, real accounts or speech):

```
PULSAR_UI_SNAPSHOT_SURFACE=map PULSAR_MAP_REVIEW_BEFORE=1 \
PULSAR_SWIFTPM_DISABLE_SANDBOX=1 CLANG_MODULE_CACHE_PATH=$PWD/macos/Pulsar/.build/clang-cache \
scripts/ui-snapshots.sh <before-dir>

PULSAR_UI_SNAPSHOT_SURFACE=map PULSAR_SWIFTPM_DISABLE_SANDBOX=1 \
CLANG_MODULE_CACHE_PATH=$PWD/macos/Pulsar/.build/clang-cache \
scripts/ui-snapshots.sh <after-dir>
```

`LiveMapBaselineFixture` freezes the pre-lane renderer for the same public fixtures.
The earlier full-harness baseline also captured assembled native modules; WebKit-backed
captures were explicitly omitted when this host could not launch helper services.

Proving matrix under each `live-map/` directory:

- `map-1-{light,dark}-{1280,280}.png`
- `map-3-{light,dark}-{1280,280}.png`
- `map-8x3-{light,dark}-{1280,280}.png`

The unit fixture reports layout/culling/hit-test CPU frame time at 200 nodes and the
Today index opening time. These are CPU measurements, not proof of GPU/compositor
60 fps on every Mac. Use the rendered fixture benchmark and Instruments for that gate.
No app installation or commit is part of this review.

## Review result (1 December)

Before captures: `<before-dir>/live-map/INDEX.md` (12 PNGs).
After captures: `<after-dir>/live-map/INDEX.md` (14 PNGs), including
`map-3-detail-light-1280.png` and `map-3-detail-dark-1280.png` driven by native Tab/Enter.
The map-only path passes in release configuration. All windows use OffscreenTestWindow.

The inspected 1280 captures retain the entire graph, full names at title/card LOD and
pinned List/Fit controls. Compact 8×3 uses face/dot LOD to prevent name collisions;
semantic names, search and inline details remain available. The callout anchors to the
actual LOD portrait, sharing geometry with painting and hit testing.

The 200-node, 60-frame offscreen redraw + raster readback report is at
`<after-dir>/live-map/frame-times.txt`: p95 2.79 ms, maximum 13.60 ms
in the last complete review run, against a 16.67 ms CPU frame budget. This includes a
transaction yield and forces a bitmap readback; it is not a physical-display GPU trace.
The 4,000-event Today index fixture opens in a few milliseconds; historical coverage is
limited to metadata available to the shared feed and events retained by the local index.

Settings checks now mint verification results only after rechecking the service/files/
permissions, sort needed actions first and collapse fresh completed rows behind Details.
Unknown results never display a completed tick; results older than 24 hours require Re-check.
Tests exercise counts, ordering and freshness without contacting a daemon or account.

Implementation files:

- `macos/Pulsar/Sources/CommandCentre/LiveMapScene.swift`: membership, mission layout, LOD face geometry, fit transforms and hit testing.
- `LiveMapRenderer.swift`, `LiveMapView.swift`, `LiveMapViewport.swift`: one Canvas, native input, pan/zoom, search and inline detail.
- `LiveMapHistory.swift`: append cursor, replay index, durations and peak live windows, excluding idle gaps.
- `RoutingFlowView.swift`, `CommandCentreConstellation.swift`, `CommandCentreView.swift`, `ModuleWorkspace.swift`: retained module integration and keyboard routing.
- `AgentBar.swift`, `Components.swift`, `Missions.swift`, `Sessions/LiveSessions.swift`: shared patterns, controls, schema-v2 mission links and word-safe status shortening.
- `SetupVerification.swift`, `SetupView.swift`: real-result verification rows.
- `Tests/LiveMapTests.swift`: 15 new map/history/verification/control-policy tests; `UISnapshotHarness.swift` and `LiveMapBaselineFixture.swift`: review matrix and frame timing.
- `Package.swift`: registers the new test sources. Existing conflicting portrait/transcript/width expectations were updated in the compatibility tests.

Final normal test recipe: **350 tests, 22 skipped, zero failures**. Integration parity and
`git diff --check` pass. The previously landed RoutingFlowReader activity/deduplication
fix and its tests remain intact. Changes are left uncommitted and are not installed.
