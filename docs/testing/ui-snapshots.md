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

The captures use `CommandCentreView`, its extracted `CommandCentreSettingsSheet`,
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
