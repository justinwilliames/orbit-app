# Wave B lane 3f — existing artifact live snapshots

The snapshot script has a separate live path requiring both
`PULSAR_ARTIFACT_LIVE_TEST=1` and `PULSAR_ARTIFACT_LIVE_URL=<existing artifact URL>`.
It builds the shipping target/tests in release mode with dependency resolution
offline, then directly executes one XCTest in a temporary agent app host. Nothing
is installed or activated. The host uses the app recipe's bundle identity because
WebKit namespaces persistent named stores by both bundle identity and store UUID.
The test checks that identity before opening the store through the same factory
used by Pulsar's claude.ai panel. Plain XCTest's bundle identity would select a
different store and cannot run this live test.

One assistant turn containing the URL exercises artifact discovery in the native
chat model. The shipping expanded pane loads that URL without page interaction,
with a 20-second navigation-finished plus document-ready bound. The same page's
pixels and title populate the shipping inline card without another load. Both
appearances use only transparent `OffscreenTestWindow` instances. No CLI runs,
publishing, sharing, visibility change, editing or deletion is performed. Popups,
form navigation and clicked links are refused; the existing WebCrypto key is
read without creating a key or opening a prompt. Other models use isolated stores.

The default script path is unchanged. The live run writes four 1280×800 PNGs and
`LIVE-ARTIFACT-RESULTS.md` directly to its output directory, preserving any existing
`visual/` fixture matrix. Sign-in/error documents are captured normally. If the
host cannot supply WebKit pixels, actual native chrome is still captured, the
report identifies the unavailable page, and XCTest fails. No substitute web page
is generated.

## Files

- `scripts/ui-snapshots.sh`: explicit live routing, offline dependency flags and temporary host setup.
- `scripts/ui-snapshots-live-main.m`: run exactly the existing-artifact XCTest under the app bundle identity.
- `macos/Pulsar/Tests/UISnapshotHarness.swift`: live URL discovery, real store injection, bounded readiness/snapshot capture and result report.
- `macos/Pulsar/Sources/CommandCentre/ChiefOfStaffPanel.swift`: one shared persistent-store factory; normal isolation stays unchanged.
- `macos/Pulsar/Sources/Chat/ChatArtifact.swift`: optional preloaded preview injection, avoiding another live page load.
- `docs/testing/ui-snapshots.md`: invocation, output and blocked-renderer behavior.

## Validation

- Native Swift suite: 517 tests, 24 opt-in skips, zero failures.
- Integration parity: seven checks passed.
- The standalone drone command refuses `wt-wave*` worktrees; its guard was left intact. Its compile inputs are unchanged.
- Shell syntax, host compilation and `git diff --check` pass.
- Compiled release live test without flags: one opt-in skip, before AppKit initialization.
- Offline host smoke: app bundle identity verified, exactly one live test selected and skipped without the opt-in.

The approved live run result is recorded in the output directory's
`LIVE-ARTIFACT-RESULTS.md`. No Git commit is created.


## Live attempt in the restricted runner

Release build passed. The app-identity host selected exactly the existing-artifact
test, then received SIGABRT in AppKit/HIServices application registration while
initializing `NSApplication.shared`. No window, real data store or artifact
navigation was reached. Further system-log access reports `Cannot run while
sandboxed`. This is a sandboxed-host registration failure; network and data-store
availability remain untested. No card title or artifact/sign-in outcome was
observed, and no PNGs were produced. The build session should rerun the documented
command in its normal GUI environment. The handover output holds the live run
log, crash excerpt and `LIVE-ARTIFACT-RESULTS.md` with all four expected PNG paths.
