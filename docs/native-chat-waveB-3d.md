# Wave B lane 3d — accounts, assignment and overflow

Built on the uncommitted lanes 3b/3c work in `feat/waveB-3b`. No commit created.

## Items

- Settings → Accounts: add an isolated CLI account, open its own `auth login` in Terminal, re-login, inspect read-only email/subscription/usage, and remove its record with an explicit option to delete its folder. Missing CLI fields show `unknown`. Named account directories are 0700; the default CLI directory is never deleted.
- Independent Orchestrator home and default worker pickers. Changing the Orchestrator home starts a fresh native conversation. Legacy 3c selection is preserved as the initial home.
- Folder-prefix assignment table. The longest directory-boundary prefix wins; otherwise the default worker is used. Swift and Python use physical paths, including macOS `/var` aliases. New requests pin their assignment before approval/login waits; existing work and recovery retain the owning account.
- Ordered overflow settings and a Wait for reset / Use overflow policy. Only CLI API billing, Codex and local models are representable. Subscription accounts cannot enter the list. API availability comes from CLI auth status; Pulsar does not collect or store an API key. The CLI executes API overflow only when it reports API authentication for that same config directory. Codex/local stubs check runtime installation and remain unavailable until a model-router `OverflowSource` execution adapter is supplied.
- Native chat, launcher seeding and resumed briefs handle limits. The launcher also checks finished background work’s bounded log tail. Empty/unavailable overflow lists wait; failed overflow is not replayed on another provider. Durable claims prevent automatic repeated overflow after restart.
- Secondary account names on session cards, session chips, Missions/inbox rows, native chat headers and log headers. Private account transcripts are indexed for live sessions and logs.

## Files

- Account metadata/rules: `macos/Pulsar/Sources/Sessions/ClaudeAccounts.swift`
- Settings: `macos/Pulsar/Sources/Sessions/ClaudeAccountsView.swift`
- Provider seam and availability stubs: `macos/Pulsar/Sources/Sessions/OverflowSource.swift`
- CLI reports, connection/home, launches and discovery: `ClaudeCLI.swift`, `ClaudeConnection.swift`, `SessionLauncher.swift`, `LiveSessions.swift`, `HeadlessSessionLogs.swift` in `Sources/Sessions`
- Native seat: `Sources/Chat/NativeChatModel.swift`, `NativeChatView.swift`
- Recovery and presentation: `Sources/CommandCentre/AnswerInbox.swift`, `AnswerInboxView.swift`, `AgentBar.swift`, `CommandCentreConstellation.swift`, `CommandCentreView.swift`, `Missions.swift`, `MissionsView.swift`, `RoutingFlowReader.swift`, `SessionSourceChip.swift`, `WorkloadBoard.swift`
- Offline launcher and identical bundled payload: `scripts/pulsar-spawn`, `macos/Pulsar/Sources/Resources/claude-integration/scripts/pulsar-spawn`
- Tests: `AccountRoutingTests.swift` (registered in `Package.swift`), `ClaudeAccountsTests.swift`, `PulsarSpawnTests.swift`, `AnswerInboxTests.swift`

## Validation

- Targeted routing/launcher/inbox run: 44 tests passed.
- Required full suite: `CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox` from `macos/Pulsar` passed: 356 tests, 18 skipped, zero failures (109.7 seconds).
- Required payload check: `bash scripts/test-integration-parity.sh` passed.
- Coverage includes two isolated 0700 accounts, independent home/default, longest-prefix/boundary routing, queued assignment pinning, mapped stall recovery, ordered overflow without subscription rotation, empty-list waiting, post-seed limits (immediate and delayed), fresh-conversation replay prevention, CLI-only API detection, credential-write grep guard, and rendered/accessibility-checked account labels using `OffscreenTestWindow`.
- New asynchronous tests use `SafeSleep`; no debug-only branches were introduced.
