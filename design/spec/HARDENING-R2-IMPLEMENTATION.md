# Hardening R2 implementation and verification

Worktree: `feat/redesign-foundation`. No commit made. All fixtures are synthetic; no account session audit or service submission was performed.

## Adopted implementation decisions

This amendment records the responsive and typography choices requested by R2-16; it supplements the supplied main-checkout SPEC rather than silently creating a second set of values.

- Inspector: canonical width **420pt**. Side detail requires **640pt** of remaining main content after its 8pt inset, so the breakpoint is **1068pt**. Slack yields while detail is open. Below that breakpoint detail fills the content area with Back. Below 972pt, toggled Slack has its own full-content mode with Back. Workload uses vertical sections below 1000pt of actual main-pane width; larger boards scroll visibly and omit empty columns.
- Selection: solid selection border, separate native focus effect. The area underline is dark-appearance-only. Status headings are readable text unless they actually fold.
- Surfaces: `cardSurface` is white / white at 2%; `controlFill` names the translucent control role; `raised` is the opaque raised surface. Removed the ambiguous `raisedSurface` and `surfaceRaised` aliases. Enabled accent text uses #4F46E5 / #A5B4FC; dark tertiary is opaque #A1A1AA.
- Typography: native content uses the registered Inter, Bricolage and JetBrains faces with existing logged fallback. Embedded service UI/content uses the system stack; semantic code and service-specific typefaces remain intact. This explicitly amends the previous blanket content-font skin contract; no WOFF2 feasibility work was reopened.
- Accept: a proposal's title is not an execution instruction. A title-only proposal has no Accept. Supported supplied instruction fields are preserved for reading in detail. Only the proposal inspector offers Accept, alongside the complete instruction and source report. Questions/reviews use Reply in chat / Open pull request. Sending hands work off; it does not resolve the source request.

## Owner decisions and conflicts

The requested illustrative Map stream and always-on subtle core motion remain while visible. This overrides the conditional suggestion in R2-12 to cut the constellation and any interpretation of R2-13 that would pause ambient motion merely because routing is idle. Rendering pauses for app hide, window hide/close/minimize/occlusion, hidden Map and Reduce Motion. The speaking strip remains, with 28pt reserved height and a bounded overlay. Accept remains a background send five seconds after explicit activation; no second send click is required. Its Undo remains global until the durable dispatch boundary. Closing the window cancels unstarted work.

## Fix ledger

“Done” refers to implemented behavior and automated checks. Remaining production UI/performance verification is called out explicitly; this is not a production delivery or visual sign-off.

| ID | Status | Implementation / evidence |
|---|---|---|
| R2-01 | Done | `OrchestratorSender.swift`: append-only `accept-journal.jsonl`, full UUID nonce, request/action identity, frozen destination and payload SHA-256; file synchronization, full fsync and directory fsync before dispatch. OS file locking and a fresh queue/dispatch identity check prevent stale app processes from attempting the same action. Restart converts dispatched to unknown and queued to cancelled, without launching tasks. Corrupt/unwritable journal and legacy ledger errors lock sending. Explicit read-only reconciliation checks the original conversation's full payload digest, without retry. Restart, duplicate-click, before/after-dispatch persistence-failure tests in `HardeningR2Tests.swift`. |
| R2-02 | Done | `WorkloadCardItem.action` exists only for the matched typed proposal with an explicit instruction. `AcceptedAction` freezes that request/context/instruction; request/action identity deduplicates inspector/card access. No inherited first proposal in `AgentNode.context`. Accept appears only after opening the complete proposal detail. Source work stays unresolved after send. |
| R2-03 | Done | `AgentMapSnapshot.requestNodes/requests` derive from flat records plus uncapped older-run fallback before presentation limits. Waiting/Gone quiet, ordering, request-count badge, headers and navigation use that collection. Age is per request; old blocks go to Gone quiet. A synthetic 36-run, 72-request reader fixture proves every request survives routine folding and tucked flags; a separate 28-root fixture proves the 20-root display cap cannot limit requests. Mixed review/PR/proposal requests also use their own ages. |
| R2-04 | Partial | `ComposerCoordinator`, `ChiefOfStaffWebModel` and sender coordinate app-owned Chat/navigation/reload/Accept. Same-destination reload is avoided; occupied drafts prevent navigation/reload. Native Cmd-R uses the same preservation path. Generation, destination and exact editor are captured; full normalized equality and the single Enter occur in one evaluation. Readback requires a new user element with the full payload/nonce. UI says “Shown in Orchestrator conversation,” not server acknowledgment. Actual JavaScript fixtures pass; real WebKit/service acceptance could not be verified in this sandbox. |
| R2-05 | Done | `AcceptStatusBanner` lives above the working area, across tabs/scroll/card removal, with Undo and Shift-Cmd-Z menu command. Queued work stays undoable while awaiting the shared composer. Window close cancels unstarted work. Structured not-attempted/unknown/confirmed outcomes permit another deliberate click only after proven no-send; journal-only recovery and read-only reconciliation never resend. |
| R2-06 | Done | `CommandCentreView`, `ProgramsBoard` and layout tokens implement the pane budget and compact modes above. Empty columns omitted; scroll indicators visible. Selection and board state remain mounted during compact detail/Slack transitions. Geometry and Map renders cover 640/960/1100/1280pt; full authenticated-pane manual interaction remains unverified. |
| R2-07 | Done | Removed board/Slack click shields. Neighboring selection updates detail directly; Back/Escape closes it. Stable card focus IDs scroll/restore on close, with a surviving-card fallback on disappearance. Back receives initial detail focus; explicit Previous/Next buttons replace container-wide arrow interception. |
| R2-08 | Partial | `PanelWebView` saves/restores native responders and explicitly hides/denies keyboard input to hidden hosts. Reload menu validation requires a focused visible host; there is no visible-panel fallback. Area buttons form an accessible group with arrow selection, contextual request action names, selected traits and native focus effects. Slack has accessible adjustment and keyboard-reachable split presets. Live Tab/Shift-Tab/VoiceOver across both real web composers remains unverified because WebKit helpers are denied. |
| R2-09 | Done | Accessible accent/opaque dark tertiary tokens, non-disabled section headings and card/control surface separation. Automated contrast calculation passes resolved card/chip/tint/raised backgrounds in light, dark and both Increase Contrast appearances. Synthetic card/Map captures were inspected in both appearances; inactive-window and live VoiceOver checks remain manual. |
| R2-10 | Done | Removed duplicated suggestion chips/copy and external-link chrome from inbox cards. Proposal title identifies the request; the full instruction lives in detail. Plain section metadata; compact background rows with status_detail and time on the title row; white/2% cards; no hover lift or near-black hover border. |
| R2-11 | Done | `SpeakingStrip.swift`: fixed 28pt layout, one-line preview, at-most-three-line overlay outside flow, full history popover. A long synthetic utterance keeps the measured height exactly 28pt in quiet and speaking states. Portrait amplitude still observes Reduce Motion. |
| R2-12 | Done | Map native session buttons and collapsible routing list open the shared Workload detail/evidence, with last hop time/direction or last activity and truthful unavailable status. One bottom-left session stats line; overflow routes to List. Core and seats retained per owner decision. |
| R2-13 | Partial | `MapGeometry` precomputes paths, card positions, hop weights and packets outside the clock; static labels/controls live outside animation Canvas. At most 30Hz, 12 session nodes (fewer when rectangles would collide), 24 total packets, and +N more. Removed the separate Map metadata reader; store snapshot enriches routing. Publish routing/store only on meaningful changes, cache transcript activity for 15s, background badge polling at 20s versus 5s foreground. Added app-hide visibility gate. Release CPU profiling with both authenticated panels and measured zero paused wakeups requires an unrestricted app run and remains outstanding. |
| R2-14 | Done | Store retains last-good requests, evidence, timestamp and inspector selection on unavailable/partial reads. Reader marks partial failures instead of silently shrinking the inbox. Compact stale reason + Retry, no-sessions + Setup, no-waiting and unmatched/tucked filter states. Routing freshness reason survives running-session membership. Accessibility loading/error announcements fire once per transition. Synthetic retention/selection test passes. |
| R2-15 | Done | Divider opacity transition and animation both use Reduce Motion. |
| R2-16 | Done | Canonical inspector, dark-only underline, explicit surface roles and native/service typography boundary documented above and implemented in tokens/components/skin. |

## Additional review list

| Item | Status | Where |
|---|---|---|
| B-1 speech/status separation | Done | Quiet replaced with Speech history; strip only reports speech. Map owns workload status. |
| B-2 one stats line | Done | `CommandCentreView.mapStats`, bottom-left only; removed Canvas statistics. |
| B-3 distinct seats / You | Done | Registry-resolved Pulsar for Orchestrator, Atlas for Command Centre; resource-bundle image fallback; accented SF person disc for You. |
| B-4 composition | Done | Core portrait is at exact geometry centre; ingress on inner left/upper-left, sessions around outer orbit. Collision-aware capacity routes excess to List. Inspected compact/normal captures. |
| B-5 clipped list | Done | Top-right List overlay, width bounded to canvas; always reachable when VoiceOver is active. |
| B-6 titles | Done | Wider native session controls, two-line titles and full accessible labels. |
| B-7 routine folding | Done | Background routine runs fold into one ×N row; requests are extracted before folding. Regression test covers four runs. |
| B-8 generic chips | Done | Generic Session/Sessions/Other sessions labels hidden; real sections use plain metadata. |
| B-9 no ask | Done | No empty summary row; background cards use status_detail then supplied detail. |
| B-10 moving summary | Done | Reader keeps status_detail separately; background summary selects it first. |
| B-11 no disabled empty Accept | Done | No typed instruction means no Accept; questions/reviews never inherit one. |
| B-12 columns | Done | Actual-width vertical sections below 1000pt; visible scroll indicators above; empty columns omitted. |

## Verification

Final build/test results follow below. Standard tests retain three intentional skips: two opt-in WebKit tests and the personal session audit. The personal audit was not enabled.

The attempted local-only WebKit run (`PULSAR_WEBKIT_TESTS=1`, no network/service send) failed to initialize helpers: sandbox-extension denials for macOS services, followed by `InvalidTransition { phase: idle; targetPhase: failed(deinit) }`. This is not counted as passing runtime validation. JavaScriptCore tests execute the actual insertion/dispatch/confirmation scripts in-process and cover draft edits, editor replacement, document reset, old-message/marker rejection, one dispatch and Chat-without-send.

Synthetic Map captures are at `/tmp/pulsar-r2-snapshots/map-{640,960,1100,1280}-{light,dark}.png`; card/toolbar captures are in the same directory. No personal data is included. Full authenticated-pane keyboard/VoiceOver, occlusion wakeup measurement, release CPU profile and side-by-side 30 November task sign-off remain manual verification items. The repository currently selects Swift 5 language mode under the Swift 6 toolchain and macOS 14 package deployment; this task did not expand into a whole-app language/deployment migration.

Final required commands (both exit 0):

```sh
cd macos/Pulsar
mkdir -p .build/clang-cache
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift build --build-system native --disable-sandbox
CLANG_MODULE_CACHE_PATH=$PWD/.build/clang-cache swift test --build-system native --disable-sandbox
```

```text
Build complete! (12.41s)
Executed 73 tests, with 3 tests skipped and 0 failures (0 unexpected) in 1.769 (1.775) seconds
SetupStatus tests: 23 checks passed
```

The existing `testSubmissionExistsOnlyInExplicitAcceptedSender` passes and now guards the extracted transaction helper as well as the original sender boundary. The 23 R2 tests include real JavaScript execution, durable pre-dispatch state, restart at every journal transition, unknown persistence, duplicate clicks/stale app processes, pending Undo, write failures before dispatch and after confirmation, flat request losslessness, mixed request ages/kinds, routine collapse, last-good retention/selection, contrast, long speech height, and bounded Map geometry/renders.

Full local logs: `/tmp/pulsar-build.log`, `/tmp/pulsar-test.log`, and the unsuccessful opt-in helper run `/tmp/pulsar-webkit-test.log`. `git diff --check` passes. Existing SwiftPM cache/deprecation, unhandled-resource and concurrency warnings remain; no commit was created.
