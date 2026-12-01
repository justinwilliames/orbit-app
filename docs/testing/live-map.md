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
  culls the viewport. Modules below 680 points wide or 360 points high use the readable list. Parent cards are 300 points wide and grow for full titles; children
  use 30-point portraits on separate parent rings. All Canvas keylines use 8% of the
  head diameter/tile short dimension, with a one-screen-pixel minimum.
- Fit targets 10% padding around the whole module, using displayed LOD bounds and reserving control space in shorter hosts. The zoom
  dock is relative to Fit (0.5–3×). Pan and cursor-centred zoom suspend auto-fit. Fit and
  empty-space double click restore it. The same transform drives drawing and hit tests.
- The graph is clipped outside the controls/footer. LIVE stays in the reserved footer, so pan and zoom cannot paint connectors behind it. Activity uses a finite 12 fps clock until the last working deadline; idle ages tick once per minute, and hidden hosts schedule no frames. Fit and hit tests use a geometry cache without preparing connector routes.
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

## Owner map acceptance (wave C lane 5b)

Relative zoom 0.5× Fit collapses each family into at most three overlapping heads;
only this lowest LOD (through 0.65×) shows a count of the remaining agents. From
0.65× to 1.3×, heads fan around their parent; at 1.3× and above every sub-agent is
on its named ring and no count chip remains. Scroll, pinch, slider and keyboard
share the animated viewport destination, with immediate updates under Reduce Motion.
Pan retains the prepared geometry; a scale/LOD change refreshes the cached presentation.

The single Canvas paints edges, all cards, all heads/stacks, then labels. Paths are
polylines between tile/portrait borders, detouring through clear channels (with a
corner visibility graph fallback). Head outlines and link thickness are included
in route clearance. Painting, native hit tests, inline anchors and acceptance tests
share the same presentation. Measured name rectangles avoid heads, cards and names.

`LiveMapTests` checks proportional/minimum keylines at three scales, three-level
stack/ring/label geometry, max-zoom count removal, reverse folding, animation positions,
native scroll/pinch and absolute slider updates. Every routed AND emitted Path
segment is checked, with the 1/3/8×3/3×5 fixtures at 1280×800 and 280×480.
Axis-aligned connector culling and a deliberately blocked route have explicit tests.

`UISnapshotHarness.testLiveMapZoomAcceptanceProof` captures the shipping Canvas at
0.5×/1.5×/3× Fit, anchored on Session 1, using the public 3×5 fixture (so the lowest
LOD demonstrates a +2 count). Run through the normal snapshot script with
`PULSAR_UI_SNAPSHOT_SURFACE=map`. The six files are written directly to the output
root as `map-zoom-{1,2,3}-{light,dark}.png`; the normal 14-file fixture/detail matrix
and rendered frame report remain under `live-map/`. Before-5b captures were rendered
before changing shipping sources and retained separately in `wave-C/before-5b/`.
