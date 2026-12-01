# Wave B lane 3e — inline artifacts and CLI chat default

The chat module now opens native CLI chat behind the Claude Code connection gate. This supersedes the OFF-default review gate in the phase-0 and lane-3b reports. `chat.useNativeBeta` is retired and ignored, including saved false values. The sole web-chat override is `chat.claudeWebFallback` (false by default), exposed only as **Settings → Advanced → Use the claude.ai chat instead (temporary)**. Legacy web-chat code remains available; its page and seat watcher are not preloaded in CLI mode and are stopped when returning to CLI chat. The persistent claude.ai data store is retained for artifacts.

## Behavior

- Completed stream text, tool results, and transcript rows/revisions discover `https://claude.ai/artifact/<id>` and `https://claude.ai/code/artifact/<uuid>` links. Query/fragment/trailing slash and case-insensitive hosts work. Scheme, credentials, port, path boundaries, encoded path separators and UUIDs are validated. The two historical phase-0 plural routes remain supported.
- One card per artifact identity reconciles repeated results, assistant links, URL queries/fragments, and transcript replay. Split streaming links wait for a delimiter or block completion rather than creating partial-ID cards. Structured content-block and JSON result titles take priority over page titles; the fallback is **Artifact**.
- Visible lazy rows request thumbnails from one serial WebKit snapshot queue. Only one mini-preview renderer exists at a time; it is never interactive or embedded in a card. Completion releases the renderer, cancellation removes offscreen requests, a 12-second bound yields an icon fallback, and at most 32 image/title results are cached.
- A card opens the real URL in an expanded in-app sheet overlay using the exact existing claude.ai cookie store and process pool. Sharing, comments and versions remain page UI. Markdown links and the chat's ordinary HTTP(S) links use the same pane. Close/Escape removes the overlay without replacing, resizing or scrolling the underlying transcript. Escape while viewing a page closes it instead of interrupting the CLI turn.
- Fixture snapshots use ephemeral WebKit and CSP-restricted local placeholder HTML. Normal tests inject non-navigating web views or disable thumbnail loading. No test publishes or accesses the network by default.

## Files

- `macos/Pulsar/Sources/Chat/ChatArtifact.swift`: strict URL recognition, structured result parsing, serial thumbnails and native artifact cards.
- `macos/Pulsar/Sources/Chat/NativeChatModel.swift`: stream/transcript discovery, deduplication, title precedence, expanded-link state and CLI-default settings.
- `macos/Pulsar/Sources/Chat/NativeChatView.swift`: cards, in-app sheet, link routing, Escape/Close, advanced preference and chat module selection.
- `macos/Pulsar/Sources/CommandCentre/ChiefOfStaffPanel.swift`, `CommandCentreView.swift`: gate legacy preload/navigation, stop its page when retired, preserve its code and shared cookie store.
- `macos/Pulsar/Sources/CommandCentre/ModuleToolbar.swift`, `Sources/Views/Popover/SettingsView.swift`, `Sources/Sessions/ClaudeConnection.swift`: Advanced destination and relocation of the only fallback toggle.
- `macos/Pulsar/Tests/ArtifactCardTests.swift`, `Tests/Fixtures/artifact-stream.jsonl`, `Tests/NativeChatTests.swift`, `Tests/NativeChatRemoteTests.swift`, `Tests/ModuleSystemTests.swift`, `Tests/UISnapshotHarness.swift`, `Package.swift`: fixture, URL, parser, title, concurrency, actual card press, scroll, module-switch and snapshot coverage; explicit test registration.
- `scripts/test-artifact-card.sh`: opt-in private publication acceptance; default invocation exits before running any CLI.
- `CLAUDE.md`, this report, and historical report pointers: operating notes.

## Verification

From `macos/Pulsar`:

```sh
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox
PULSAR_UI_SNAPSHOTS=/tmp/pulsar-artifact-review CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox --filter UISnapshotHarness/testArtifactSurfaces
```

From the repository root:

```sh
bash scripts/test-integration-parity.sh
bash scripts/run-tests.sh
bash scripts/test-artifact-card.sh # must skip; no opt-in is set
```

The existing `run-tests.sh` rejects `wt-wave*` paths before compilation. To validate its inputs without changing that guard, copy the unchanged script and its explicit source/stub inputs into a temporary directory outside the wave path and run `bash scripts/run-tests.sh` there. That exact-input standalone harness passes 79 tests with no new dependencies.

Focused screenshot names (1280×800, light/dark):

- `chat-artifact-card-light-1280.png`
- `chat-artifact-card-dark-1280.png`
- `chat-artifact-expanded-light-1280.png`
- `chat-artifact-expanded-dark-1280.png`

Publication is never run by the normal suite. Only `PULSAR_ARTIFACT_LIVE_TEST=1 bash scripts/test-artifact-card.sh` asks a real connected CLI to publish one tiny private artifact, then renders its actual stream result as an offscreen card. `PULSAR_CLAUDE_BIN` can select the executable; `CLAUDE_CONFIG_DIR` can select an already connected account. It does not enable public/link sharing, run hooks, or persist the temporary transcript. This lane does not run that opt-in.

No Git commit is created.

## Final evidence

- Required full native Swift command: **516 tests, 23 opt-in skips, zero failures** (178.4 seconds). The 11 artifact cases include one deliberately skipped live-publication case. Native chat's first-stream-event to drawn-glyph measurement is **36.285 ms**, passing the 100 ms fixture budget.
- Integration parity: **7 checks passed**. `git diff --check` and `bash -n scripts/test-artifact-card.sh` pass. Invoking the live script without its opt-in skips before CLI discovery or execution.
- The repository's drone command exits with its existing `wt-wave*` guard. The same script, with byte-identical compile inputs in a temporary directory outside that path, passes **79 tests**. No dependency was added to any input of that harness.
- Snapshot capture runs the shipping types in the focused native debug harness (no debug-only UI). Its output directory is `<snapshot output directory>`.
- Local WebKit helper access is unavailable in this restricted runner. Both file-backed and in-memory CSP-restricted placeholder attempts fail to load an expanded page. The harness emits the light/dark **card** PNGs with the supported icon fallback and records the two missing **expanded** PNGs in `visual/INDEX.md`; it does not manufacture blank substitutes. Expanded captures require running the same focused harness where macOS WebKit helper services are available.
- Real claude.ai sign-in, sharing/comments/versions and private publication were not exercised. `PULSAR_ARTIFACT_LIVE_TEST=1` was never set. Work remains uncommitted on `integ/waveB`.
