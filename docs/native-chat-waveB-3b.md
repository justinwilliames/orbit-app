# Native chat: wave B lane 3b

**Current behavior:** [lane 3e](native-chat-waveB-3e.md) supersedes this report’s historical OFF-default gate. CLI chat is the default; `chat.claudeWebFallback` is the temporary web-chat override.

Native chat stays **OFF by default** (`NativeChatSettings.defaultEnabled = false`). A review gate must authorize changing it. This supersedes the historical ON-default gate in the phase 0 report.

The Orchestrator prefers the bundled resolver and starts an interactive foreground CLI under `forkpty`, with `--remote-control "Pulsar Orchestrator"`, default permissions, and an allocated session UUID. The working directory is exclusively `~/Library/Application Support/Pulsar/orchestrator-chat` (0700). Neither the launcher nor Desktop is invoked, and no window is opened or activated by the transport.

Both PTY and stream-json fallback receive only HOME, PATH, LANG, USER, TMPDIR and SHELL. No inherited Claude marker, API credential or unrelated environment variable is forwarded. First-run theme/security notices receive Enter only when their known setup text appears. Folder trust uses POSIX `realpath`, preserves unrelated `.claude.json` values, locks Pulsar writers, writes a private same-directory temporary file, fsyncs, and renames it atomically. Malformed config, redirected owned folders, and detected concurrent config changes stop startup instead of overwriting unrelated settings.

The header displays **On your phone** with the validated `https://claude.ai/code/session_…` URL only after the active Remote Control line and URL both arrive. Unsupported/failed startup or a bounded startup timeout selects phase 0 stream-json and labels the header **Phone unavailable · stream-json fallback**. No user input reaches the PTY before Remote Control activation; fallback transfers the pending turn once. An established interactive session never silently retries a delivered turn through fallback.

Conversation rows come from the allocated session's JSONL transcript. The tail reads only appended bytes, preserves split UTF-8/records, fails closed on replacement/truncation, and deduplicates by message UUID. Same-UUID text revisions update the existing row. Phone and local user rows share that source; Pulsar does not optimistically insert a second local row. Tool-use/result records use the existing compact rows, artifact and mission rendering. Input uses one bracketed paste followed by Return; control characters in a draft cannot inject terminal navigation or additional submissions.

Interactive permission menus use the shared permission cards above chat and in Missions, with the same Waiting on you state and ten-minute default timeout. Only recognized one-shot Yes/Allow once choices can be approved; persistent choices are never selected, unsupported choices cannot be approved, and timeout denies (Escape for unknown menus). Transcript evidence that a permission completed on the phone cancels the stale permission card. The phase 0 structured permission path remains intact. Return, Shift-Return, Escape, Command-K, queued turns and the offscreen render measurement remain covered by the existing chat tests. SafeSleep is used outside views.

## Verification

`NativeChatRemoteTests.swift` uses temporary homes and authored fake executables only. It adds these tests:

- `testEnvironmentIsMinimalAndRemovesAllClaudeMarkers`
- `testTrustIsAtomicPreservesConfigAndOnlyAcceptsOwnedFolder`
- `testTrustRejectsMalformedConfigAndSymlinkFolderWithoutChangingEither`
- `testTranscriptTailReadsOnlyNewBytesAndPreservesSplitRecords`
- `testFakePTYSetupCleanEnvironmentBidirectionalTranscriptAndUUIDDedupe`
- `testFakePTYUnavailableUsesActualStreamJSONFallbackOnce`
- `testPTYPermissionAllowOnceDenyAndUnknownMenuNeverPersistApproval`
- `testUnsupportedRemoteControlFallsBackBeforeSendingAndRetainsPhase0Wire`
- `testStartupTimeoutFallsBackAndLateRemoteOutputCannotSendTwice`
- `testTranscriptRevisionsToolsAndResumeReplayDoNotDuplicateRows`
- `testPhonePermissionResolutionCancelsStaleInlineApproval`
- `testSplitRemoteURLWaitsForTerminatorAndStartupEscapeDoesNotFallback`
- `testAssistantAndDurationCompletionAdvanceQueueOnlyOncePerUserUUID`

The real PTY fixture asserts terminal descriptors, setup Enters, clean child environment, exact single multiline input delivery, duplicate phone UUID handling, Deny on timeout and child teardown. The fallback fixture exercises both a real PTY and real phase 0 pipes. Trust verification holds an open reader across replacement and checks inode change, complete old/new JSON, 0600 config, 0700 folder and unchanged unrelated projects. New test sources are explicitly registered in Package.swift. No new test creates a window; phase 0 UI tests use OffscreenTestWindow.

Run from `macos/Pulsar`:

```sh
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox
```

Then run `bash scripts/test-integration-parity.sh` from the repository root.

Live account/phone validation is intentionally not repeated: this lane's evidence is the supplied 1 December hand trial plus deterministic offline tests. Terminal UI wording is version-dependent; only recognized setup/permission controls are automated. Rendering cadence in PTY mode follows the CLI's transcript writes, including appended text revisions; no token-level transcript cadence is claimed. The stream-json fallback retains phase 0 partial-message streaming. Native chat remains off pending review.

## Files

- `macos/Pulsar/ChatPTY/ChatPTY.c`, `macos/Pulsar/ChatPTY/include/ChatPTY.h`: async-signal-safe forkpty/exec and wait-without-reaping bridge.
- `macos/Pulsar/Sources/Chat/ChatPTYTransport.swift`: PTY I/O, minimal environment and locked process lifecycle.
- `macos/Pulsar/Sources/Chat/ChatWorkspace.swift`: owned directory, atomic trust and incremental transcript reader.
- `macos/Pulsar/Sources/Chat/ChatRemoteTransport.swift`: interactive setup, Remote Control detection, input, permissions and fallback.
- `macos/Pulsar/Sources/Chat/ChatTransport.swift`: transport events and clean phase 0 environment.
- `macos/Pulsar/Sources/Chat/NativeChatModel.swift`: transcript rows, UUID reconciliation and phone/fallback state.
- `macos/Pulsar/Sources/Chat/NativeChatView.swift`: phone link, fallback header and disabled unsupported approval.
- `macos/Pulsar/Tests/NativeChatRemoteTests.swift`: offline PTY/transcript/trust/permission regressions.
- `macos/Pulsar/Tests/PulsarSpawnTests.swift`: wait for detached fake CLI argv and parent metadata before asserting, using a three-second argv bound and preserving the existing two-second metadata bound and preventing an unrelated array-index crash during the full-suite gate. Its subprocess helper drains both pipes concurrently and polls with SafeSleep instead of blocking a Swift task in waitUntilExit.
- `macos/Pulsar/Package.swift`: C target dependency and explicit new test source.
- `CLAUDE.md`, `docs/native-chat-phase0.md`, `docs/native-chat-waveB-3b.md`: operating notes, current OFF gate and evidence.

Existing phase 0 chat regressions retained:

- `testJSONLinesFramesEveryByteIncludingSplitUTF8AndRejectsMalformedAndOversize`
- `testReplayStreamingReconciliationToolArtifactMissionAndPermissionWire`
- `testAllowOnceDenyTimeoutCancellationAndStagingNeverSends`
- `testQueueResumeAndLateGlyphGenerationCannotContaminateNewTurn`
- `testArtifactURLValidationAndMarkdownTraits`
- `testKeyboardReturnShiftReturnAndEscape`
- `testSettingsOverrideAndTransportFailuresFailClosed`
- `testFakeCLIReplayMeasuresSubmitEventAndDrawnGlyphUnder100msOffscreen`

The full-suite fixture stabilization covers `PulsarSpawnTests.testAppDownSeedsThenResumesWithoutOpenAndLinksMissionParent`, `testApprovalOffQueuesThenOneClickStartsOnlyApprovedRequest`, and the parent-metadata wait shared with `testAppUpDesktopAndChildrenUseSpawningSessionInsteadOfDesktopContainer`.


## Final result

The required full `swift test --build-system native --disable-sandbox` command passed (exit 0) with `CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache`, including all 21 chat tests (13 new Remote Control regressions and 8 phase 0 regressions). Existing service-access/live-account opt-in skips remain; no chat tests are skipped. `bash scripts/test-integration-parity.sh` passed. Native chat remains OFF by default; live account/phone revalidation and enabling the review gate were intentionally not performed. No Git commit was made.
