# Native CLI chat: phase 0

**Current behavior:** [lane 3e](native-chat-waveB-3e.md) supersedes this report’s historical OFF-default gate. CLI chat is the default; `chat.claudeWebFallback` is the temporary web-chat override.

**Current release gate: native chat stays OFF by default pending review.** See [wave B lane 3b](native-chat-waveB-3b.md) for the interactive Remote Control implementation and offline evidence. The ON-default statements below describe the historical phase 0 trial.

Decision: **GO for native chat beta; NO-GO for replacing every desktop capability.** The compiled beta default is ON only after the complete test suite and <100 ms render check pass. Explicit saved preferences override it. Live connector access, permission approval, artifact publication, and session messaging remain untested.

`macos/Pulsar/Sources/Chat` is an independent module selected by **Use native chat (beta)** in the Orchestrator slot. Switching it off stops its CLI, retaining its draft and in-memory resume ID. Mission/session context is staged for review, never sent automatically. Remote session rows stage context in native mode; disable the beta to use the original remote web panel.

## Capability evidence and fallbacks

“Replay” means the committed, authored public stream-json recording replayed by a fake executable over real OS pipes. It is not a transcript of a real Claude turn. No new test invokes Claude, an account connector, publication, speech, or account-backed web navigation. Every test window is OffscreenTestWindow. Artifact configuration tests use an in-memory data store without loading a URL.

| Capability | Works in CLI / module | Evidence and fallback |
|---|---|---|
| Foreground stream-json / streaming markdown | Yes in replay | Actual process pipes; byte-by-byte UTF-8 framing; final-message reconciliation; native headings, lists, code, emphasis. No live model-latency claim. |
| Submit → first stream event | **283.909 ms**, replay | Independent `ChatSubmitToFirstEvent` signposts. Includes fake Python startup and 5 ms replay cadence. |
| First stream event → first drawn glyph | **20.678 ms**, replay | `ChatFirstEventToGlyph` ends after NSTextView draws real text; an offscreen bitmap forces drawing without showing a window. Test asserts <100 ms. |
| Compact expandable tool activity | Yes in replay | Start, partial tool JSON, final input and result reconciliation; offscreen UI screenshot inspected. |
| Inline Allow once / Deny / timeout | Yes in replay; live untested | `--permission-prompt-tool stdio`; correlated control requests/responses; Allow returns unchanged `updatedInput` without lasting permissions. Fake CLI receives one Allow and two Deny replies, including timeout. Unsupported requests fail closed. Live validation needs a separately authorized trial. |
| Keyboard / queue / interrupt | Yes in replay | Return sends, Shift-Return inserts newline, Escape sends a control interrupt, Command-K opens inline actions. Queues serialize turns; interrupt discards queued work. IME marked text retains normal handling. |
| Resume | Yes in replay | Init/result session IDs retained in memory; restarted process gets `--resume`. No live attach or background turn. Persisted history belongs in the future module system. |
| Mission widget | Yes in replay | Tool-result JSON contract: `{"type":"pulsar.mission","version":1,"title":"…","status":"…"}` renders a native card. |
| Artifact tool | **Present** in live init | `Artifact`, `ArtifactComments`, `ArtifactData` appeared. No Artifact call or publication. |
| Artifact card / cookies / pane | Yes in replay/configuration; signed-in navigation untested | Tool-result claude.ai artifact links create cards. Clicking alone creates a WKWebView using the Orchestrator's exact persistent data store and shared process pool. Verify signed-in viewing separately; tests never navigate it. |
| Slack | Unestablished; absent by name in init | No read. Future fallback: explicitly authorized ToolSearch discovery or a configured local MCP server. |
| Braze | Unestablished; absent by name in init | No read. Same discovery/local-MCP fallback; writes remain outside the trial. |
| Hex | Unestablished; absent by name in init | No read. Same discovery/local-MCP fallback. |
| Notion | Unestablished; absent by name in init | No read. Same discovery/local-MCP fallback. |
| HubSpot | Unestablished; absent by name in init | No read. Same discovery/local-MCP fallback. |
| Gmail | Unestablished; absent by name in init | No read. Same discovery/local-MCP fallback. |
| Drive | Unestablished; absent by name in init | No read. Same discovery/local-MCP fallback. |
| SendMessage / session tools | Present; live two-way untested | Init includes `SendMessage`, `ListAgents`, `Task`, `TaskStop`. Keep desktop session workflows until a separate authorized messaging test. |
| Browser control | Absent by name in init | `WebSearch` is present, not browser control. Future fallback: explicitly configure a local browser MCP server. |
| CLAUDE.md / hooks / skills | Unestablished | Probe disabled hooks to prevent speech/outward effects and used a throwaway directory. `Skill` appears, but proves neither project skill loading nor SessionStart output. Future fallback: isolated inert hook/skill fixtures. |
| `--bg` / attach two-way trial | Not run | Superseded by this lane's explicit “never --bg”. Foreground stream-json plus resume is implemented. |
| Desktop process flags | Unavailable | Sandbox denied `ps -axo command`. Local bundled CLI metadata and the successful init probe establish stdio flag support. No process contents retained. |

## Sole live probe

Bundled Claude CLI 2.1.330, temporary working directory, no-op prompt forbidding tool use, file reads, writes, sends, publishing and speech; hooks disabled; `--no-session-persistence`. Terminated immediately on `system/init`. Only tool names were retained, with no assistant content, account metadata, tool results or secrets. The probe was not repeated.

Init tool names:

`Task`, `Artifact`, `ArtifactComments`, `ArtifactData`, `AskUserQuestion`, `Bash`, `CronCreate`, `CronDelete`, `CronList`, `DesignSync`, `Edit`, `EnterPlanMode`, `EnterWorktree`, `ExitPlanMode`, `ExitWorktree`, `ListAgents`, `Monitor`, `NotebookEdit`, `PushNotification`, `Read`, `ReportFindings`, `ScheduleWakeup`, `SendMessage`, `Skill`, `TaskStop`, `ToolSearch`, `WebSearch`, `Workflow`, `Write`.

Absence from init does not prove permanent unavailability: ToolSearch may discover deferred tools. No discovery or connector read was authorized in this lane.

## Validation

Run in `macos/Pulsar`:

```sh
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox
```

Final ON-default gate: **256 tests, 0 failures, 15 existing opt-in skips**, including all 8 native chat tests, in 53.371 seconds. The same complete suite also passed before changing the default. Existing skips cover WebKit/service-access and opt-in platform checks; no new chat test is skipped.

The fake executable replays the public fixture at a 5 ms event cadence, waiting for correlated permission replies over stdin. POSIX stdout reads return available bytes immediately, avoiding bounded Foundation read buffering. A serial stdin queue prevents full pipes blocking the UI. No sleeps in SwiftUI views; permission timeout uses SafeSleep in the model. Render callbacks carry turn generations so previous messages cannot satisfy a later turn's latency check. The first event is the first partial-message `stream_event`, not the tool-inventory `system/init` message. Latencies above measure fixture execution, not real model response time or physical display scan-out.

No app install, push, account mutation, connector read, speech, or artifact publication was performed. The checkout’s shared Git metadata is read-only in this sandbox: staging on the original worktree was denied. A portable commit bundle was prepared using separate writable Git metadata; the original branch reference could not be advanced.

## Files changed

Paths below are relative to `macos/Pulsar` except the last two:

- `Sources/Chat/ChatTransport.swift`: process, async ordered stdin, incremental stdout, wire encoding and framing.
- `Sources/Chat/NativeChatModel.swift`: stream/tool/permission/widget state, queue/resume, signposts and beta setting.
- `Sources/Chat/NativeChatView.swift`: markdown, keyboard composer, compact tools, inline permissions/actions, mission/artifact cards and artifact-only web pane.
- `Sources/CommandCentre/CommandCentreView.swift`: select module slot; avoid hidden legacy chat focus/reloads.
- `Sources/CommandCentre/ChiefOfStaffPanel.swift`: shared process pool and native draft staging.
- `Sources/Sessions/ClaudeConnection.swift`: beta toggle in CLI settings.
- `Sources/Support/SessionLink.swift`: stage remote-session context for review in native mode.
- `Tests/NativeChatTests.swift`, `Tests/Fixtures/native-chat-stream.jsonl`, `Package.swift`: fixture tests and explicit source registration.
- `CLAUDE.md`, `docs/native-chat-phase0.md`: operating notes, capability evidence and gap fallbacks.
