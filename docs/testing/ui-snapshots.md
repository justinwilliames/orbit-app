# UI design review snapshots

Run `scripts/ui-snapshots.sh /tmp/pulsar-ui-review` on macOS. It compiles the shipping
Pulsar target and XCTest harness in release configuration, using the same native
build-system fallback as `build-pulsar-app.sh` when the Metal toolchain is absent.
It does not install or launch Pulsar. The source policy build plugin still runs.
No `DEBUG` conditional changes the UI. Snapshot metadata comes from the app
recipe’s `Info.plist`; the copyright label uses generic contributor text.

Alternatively, set `PULSAR_UI_SNAPSHOTS=<output directory>` and run
`swift test -c release --filter UISnapshotHarness` in `macos/Pulsar` (add
`--build-system native` if needed). With the variable absent or empty the test skips
before initializing AppKit, models, or windows. In an automation runner that already
sandboxes child processes, `PULSAR_SWIFTPM_DISABLE_SANDBOX=1` disables only SwiftPM's
nested build sandbox. Module-cache environment overrides can point into `/tmp`.

Output is `<output directory>/visual/*.png` plus `visual/INDEX.md`, which records
every surface, fixture, window size, encoded pixel size, appearance, and byte count.
The main windows include the native unified toolbar at 1440×900 and 1280×800.
All PNGs are at most 300,000 bytes; 1280×800 stays exactly 1 pixel per point.
When necessary the encoder reduces RGB precision, then downscales other variants.
The test checks pixel variance before encoding and again after decoding each PNG.

One offline test owns the whole manifest, so artifact captures cannot overwrite the
workspace inventory. Earlier unindexed native-module and System Health filenames
are removed on the next run. Wave B captures every module preset (Default, Mission
control, Map focus) at 1440 and 1280, Settings General/Accounts/Voice/Models/Panels/
Setup/Advanced with overlapping scroll segments, CLI chat with an inline artifact
and permission above it, System Health at 1280 and 360, Spinning and Stuck recovery
cards, the model-watch Apply proposal, and meeting-muted status. Every variant has
native rendered-content assertions in both light and dark. The full presets keep
all modules; additional explicitly labelled native preset/state captures hide the
unrelated Slack web module so those surfaces can still be reviewed in a restricted
runner. Content failures remain XCTest failures, omit the rejected PNG, and are
listed in INDEX. The index is checkpointed after each capture, including failures;
one failure no longer aborts the matrix or escapes through AppKit teardown. Missions assertions are
scoped to that module, including sent/delivered/refused/stale/disconnected/daemon-down
and permission-waiting states. Settings account and provider reads use fixture data.

The captures use `CommandCentreView`, `SettingsView`, its extracted `CommandCentreSettingsSheet`,
`OnboardingView`, `PopoverRootView`, `AboutView`, `ChiefOfStaffPanel`, and `SlackPanel`.
The inspector is opened through the real workload presentation. Sign-in popup chrome
and the Settings web-panel sheets use the same shared SwiftUI types as the app.
Scrollable settings and roster content is captured in overlapping segments; Missions also captures the
horizontal scroll end. The map uses `CommandCentreFixture` values `1`, `3`, `8x3`.
The branch has eight onboarding steps, including **Connect to Claude**, rather than
a separate Connect Claude Code wizard; both connection states use a fake CLI result.

`UISnapshotMode` is explicitly opt-in and always compiled. It isolates preferences,
config, history, activity, photos and web stores, disables personal readers, and
substitutes fake setup probe results. The harness never connects to the running
daemon. WebKit loads only local grey-block HTML in nonpersistent stores; both CSP
and the navigation policy block external content. No authentication or permission
prompt is opened. Windows are exclusively `OffscreenTestWindow` instances with
alpha zero, pinned at (-40000, -40000), and ignore mouse input. WebKit snapshots are
composited at the actual pane positions because its content is remotely rendered.

The harness must run by itself with the snapshot variable set; other tests may
intentionally exercise normal runtime behavior. Review images before using them
for design decisions; this harness is a surface inventory, not a golden-image diff.

If the host blocks WebKit helper services, the test fails and omits affected PNGs,
records their filenames in `INDEX.md`, and continues capturing native surfaces.
It never substitutes blank images. Such an index is explicitly an incomplete run.


## Read-only live artifact captures (explicit opt-in)

With the account owner's approval to view an existing artifact, run:

```bash
PULSAR_ARTIFACT_LIVE_URL=https://claude.ai/artifact/<existing-id> \
PULSAR_ARTIFACT_LIVE_TEST=1 PULSAR_SWIFTPM_DISABLE_SANDBOX=1 \
bash scripts/ui-snapshots.sh /path/to/output
```

Both live variables are required. This builds tests and selects only
`UISnapshotHarness/testLiveArtifactSurfaces`, keeps dependency resolution offline,
and never invokes the separate live-publication test or any CLI. With either
variable absent the script's existing fixture matrix remains unchanged.

The script directly executes a temporary test host with Pulsar's bundle identity
(no installation, Launch Services or activation). WebKit scopes named stores by
both bundle identity and UUID; using plain `swift test` would select a different
store. The live test verifies that identity before opening the exact persistent
website-data-store identifier used by Pulsar's claude.ai panel, and uses the
shipping chat, card and expanded pane. It injects
one assistant turn containing the supplied URL, loads that URL passively in an
`OffscreenTestWindow`, and waits up to 20 seconds for navigation to finish and
`document.readyState` to be `complete`. Page subresources load normally. The
loaded page's pixels/title are reused for the card without another request.
Preferences, accounts and permissions remain isolated. The test only reads the
existing WebCrypto key; it does not create a key, open a popup, interact with the
page, publish, share, change visibility, edit or delete account content.

Outputs are directly in the supplied directory (not `visual/`):

- `chat-artifact-card-live-{light,dark}-1280.png`
- `chat-artifact-expanded-live-{light,dark}-1280.png`
- `LIVE-ARTIFACT-RESULTS.md`, recording the displayed card title and page outcome.

Sign-in and error documents are captured as loaded. If WebKit services or store
access are blocked, the test still captures the actual native card and expanded
pane, records that web pixels were unavailable, and fails instead of claiming
that the artifact rendered. It never substitutes a fake web document. Existing
fixture screenshots and their index are left intact.
