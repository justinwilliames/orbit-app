# Wave B lane 3c — workspace Claude accounts

The existing Pulsar workspace has one selected account in **Settings → Claude accounts**. The Orchestrator and newly requested sessions use that account. Selection is explicit; account status checks, usage limits, Remote Control fallback, and reset recovery never change it. A Settings change starts a new Orchestrator conversation. Already queued requests and already launched sessions retain their original account.

`ClaudeAccounts.swift` persists only account names and workspace selection in `~/Library/Application Support/Pulsar/workspace-account.json`. Named CLI config folders live at `~/Library/Application Support/Pulsar/accounts/<name>` and are created/repaired to `0700`, with directory ownership and redirect checks. Default has no config override and keeps the normal CLI config and transcript paths.

**Add account** creates the folder and, on that button click, opens Terminal with exactly:

```sh
CLAUDE_CONFIG_DIR="<folder>" "<cli>" auth login
```

The CLI owns login and its config contents. Pulsar does not acquire credentials. Each account's connection status comes from `auth status` with that account's clean environment. Optional API-key overflow is displayed only when the CLI reports the corresponding `authMethod`; configure it in the CLI. Pulsar neither supplies an API key nor sets authentication environment variables.

Native PTY chat, stream-json fallback, launcher status/READY/brief/stop, and inbox resumes use the chosen account. The only Claude environment variable added for a named account is `CLAUDE_CONFIG_DIR`. The default adds none. All paths use lane 3b's HOME/PATH/LANG/USER/TMPDIR/SHELL allowlist; launcher children additionally receive Pulsar's parent-session attribution. Incoming Claude markers, a stale config directory, external authentication environment variables, and unrelated environment values are excluded.

Requests and launch records carry the account name so approval delays, app/offline handoff, stop, and inbox resume preserve ownership. Named chat trust/transcript paths also use its config folder. Account checks cannot override a more recent Settings selection with stale results.

A rejected CLI usage-limit event or limit error identifies the account, clears queued native turns, and stops generation. PTY startup limits never trigger the stream-json fallback. Native chat stays blocked until lane R calls `usageWindowDidReset()` for the reset window. Launcher seed failures retain their durable intent and are not retried automatically. This lane does not implement reset scheduling or switch accounts to obtain more capacity.

Validation lives in `ClaudeAccountsTests.swift`, registered in `Package.swift`, and additional `PulsarSpawnTests.swift` cases. It uses temporary homes, fake CLI processes, a fake chat transport, and a source grep for credential APIs; it does not log in or access a real account. Coverage includes folder modes, exact quoted login commands, unchanged Default paths, per-account status/auth-method display, account pinning across Settings changes, both native transport environments, offline spawn environments, and simulated limits with no rotation or fallback.

Required checks:

```sh
cd macos/Pulsar
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox
cd ../..
bash scripts/test-integration-parity.sh
```

Implementation files:

| Area | Files |
| --- | --- |
| Account metadata, folder creation, Settings UI, auth-method display | `Sources/Sessions/ClaudeAccounts.swift` |
| CLI status/environment and connection checks | `Sources/Sessions/ClaudeCLI.swift`, `Sources/Sessions/ClaudeConnection.swift`, `Sources/Views/Popover/SettingsView.swift` |
| Workspace account binding, limit state and header | `Sources/Chat/ChatWorkspace.swift`, `ChatRemoteTransport.swift`, `ChatTransport.swift`, `NativeChatModel.swift`, `NativeChatView.swift` |
| Shared usage-limit recognition | `Sources/Sessions/ClaudeUsageLimit.swift` |
| Queued launches, records, stop and inbox delivery | `Sources/Sessions/SessionLauncher.swift`, `Sources/CommandCentre/AnswerInbox.swift` |
| Offline spawn and bundled parity | `scripts/pulsar-spawn`, `Sources/Resources/claude-integration/scripts/pulsar-spawn` |
| Tests and registration | `Tests/ClaudeAccountsTests.swift`, `PulsarSpawnTests.swift`, runner signatures in `SessionLauncherTests.swift` / `AnswerInboxTests.swift`, `Package.swift` |

Swift source/test paths in this table are relative to `macos/Pulsar`; `scripts/pulsar-spawn` is relative to the repository. Lane 3b changes already present in the working tree are retained.

Final verification: the required native Swift test command passed **340 tests, 18 skipped, 0 failures**, including the eleven new account/spawn cases. `bash scripts/test-integration-parity.sh` and `git diff --check` passed. Verification used fake account homes and CLI fixtures; no account login was performed. Work remains uncommitted on `feat/waveB-3b`.
