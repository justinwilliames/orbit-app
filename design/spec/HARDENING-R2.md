# HARDENING R2 — rebuilt app adversarial review

Reviewed 1 December 2026. **16 findings: 3 block, 11 major, 2 minor. Verdict: BLOCK.** Block means unsafe action delivery or lost actionable work; major means a material interaction, accessibility, performance, or visual-quality failure; minor means a bounded consistency defect.

Code reviewed: branch `feat/redesign-foundation`, HEAD `3c171d35c917a21eaf81c4174ea3bfb116f5a738`, at `/private/tmp/claude-502/-Users-justinwilliames-code-pulsar/9af282ee-fcbf-4694-9aa9-b0c592e205d3/scratchpad/wt-r1`. Unless qualified, Swift paths below are relative to `macos/Pulsar/Sources/CommandCentre/` in that worktree. Specification and R1 are the supplied files in the main checkout, not assumed copies in the worktree.

All four supplied JPEGs were opened and inspected as images: `workload-light.jpg`, `workload-dark.jpg`, `map-light.jpg`, and `map-dark.jpg`, under `design/ux-review-2026-12-01/redesign/`. They are main-column captures: the cropped trailing content is not proof that the complete window clips those controls. No app input, sends, builds, or tests were executed. Findings distinguish source-proven behavior from runtime risks; CPU, VoiceOver behavior, and real claude.ai delivery remain unmeasured.

The benchmark is Orbit's actual implementation: `~/code/get-orbit/app/page.tsx:439,573` uses white/light and white-2%/dark cards, while `app/globals.css:265` styles inline code. Its display face is reserved for editorial moments (`app/layout.tsx:55–77`). `design/navigation-research.md` supports labeled toolbar navigation and menu shortcuts, but explicitly does not verify Linear/Things visual polish. No measured claim of “10x better than 30 Nov” follows from these screenshots.

R1 adjudication matters: `SPEC.md:84–91` explicitly retains illustrative Map motion and the speaking strip. Their existence is not a defect. The defects below concern correctness, cost, usefulness, and the adopted requirement that speech must not move content. Native toolbar installation, menu equivalents, separate persistent web stores, sibling card/action buttons, solid selection borders, font registration with logged fallback, and a text list beside the Map are real improvements.

## Send-path answer

**No background auto-send initiator was found.** `WorkloadBoard.swift:250` is the sole call site of `OrchestratorSender.accept`; deliberate button activation, including keyboard/VoiceOver activation, starts its timer. Chat inserts text, with native paste only after an unchanged insertion; it does not synthesize Enter (`ChiefOfStaffPanel.swift:64–106`). The only synthesized submission is `OrchestratorSender.swift:188`.

**The eventual send needs no new click.** Five seconds after Accept, its retained task can send while another area is selected or the window is closed. Repeated activation of the same item is blocked in the same process, distinct Accepts serialize, and each `submitOnce` performs one Enter dispatch without retry. **Those facts do not establish durable once-only delivery:** restart after an ambiguous send can resend; two different cards can authorize the same proposal; and composer edits between insertion and dispatch can be included in the send. Readback checks a user-message marker, not a server acknowledgment. Details follow.

## Findings

### R2-01 — block — once-only protection ends at process lifetime

**Evidence:** `OrchestratorSender.swift:61–67,85–102,118–131,173–199`.

Only confirmed item IDs are persisted, after the send. Nonces, attempts, pending state, and unconfirmed outcomes live in memory. Reproduction by control flow: Accept → Enter dispatch reaches the page → confirmation times out or the app terminates before the atomic write → restart → the same item is acceptable again → a new nonce and another dispatch. The `.persistenceFailed` path has the same restart exposure. An unreadable/corrupt ledger silently becomes an empty set. Successful atomic writes protect against partial files, not this send-before-write gap.

**Concrete fix:** persist an operation journal before dispatch: stable request/action identity, full nonce, frozen destination and payload digest, and a dispatch-intent state. Refuse dispatch if that write fails. Restore uncertain operations as “Delivery unknown,” reconcile them against the original conversation, and never automatically redispatch them. Fail closed on ledger corruption and provide recovery. Persist confirmation separately. Browser automation cannot promise exactly-once server execution; use server idempotency if available, otherwise provide durable at-most-once attempts and explicit ambiguity. Verify restart at every transition, including persistence failure after a page echo.

### R2-02 — block — Accept can authorize an unrelated action and duplicate it across cards

**Evidence:** `WorkloadBoard.swift:12–19,247–253`; `AgentMapStore.swift:75–76,143–156,568–576`; screenshot pair `workload-*.jpg`, “Bloods not-booked chaser” block/proposal cards.

A proposal card resolves its own proposal title, but every other request uses `node.context.suggestedReply`, which is simply the first proposal's title. A question asking for a gallery lock can therefore Accept an unrelated proposal to create a chaser flow. The question and proposal have different item IDs, so both can send the same action despite the per-item guard. The screenshots already show the same suggested flow on two cards. A PR/review card can inherit that proposal too. Most questions have no proposal and instead show a disabled, unhelpful Accept.

**Concrete fix:** bind a typed action to the particular request, including its source identity and actual instruction. Until questions/reviews have such an action, cut Accept from them and offer “Reply in chat” or “Open pull request.” Put one “Send proposal to Orchestrator” action on the proposal and deduplicate by that action's identity, not by whichever card displayed it. Read the proposal's meaningful instruction/evidence before authorizing it; its title alone is a weak execution contract. Keep unresolved work visible after handoff; a message sent is not a completed request.

### R2-03 — block — Workload is still not lossless

**Evidence:** `AgentMapStore.swift:139–177,191–196,420–425,471–520`; `WorkloadBoard.swift:37–47,86–98,150–151`; `SPEC.md:87`.

`needs` and `quietNeeds` walk `allNodes`, the presentation tree. That tree omits `olderRuns`, ungrouped sessions older than seven days, and ungrouped roots beyond the 20-root cap. `workloadNodes` retains the flat records, but the board only expands request cards from those incomplete needs collections. An unresolved proposal on an older routine run becomes a generic session card with no proposal request/action; a waiting session outside the tree can land in Idle instead of Waiting on you. Old blocked needs go to the extra “Blocked, older” group rather than the specified Gone quiet group.

The badge and headers count unique sessions, although one session can expose several decisions. The board also groups requests back by session, losing the shared urgency ordering. The existing test `Tests/CommandCentrePolishTests.swift:21–31` actually expects the unresolved older run to be omitted; it is not evidence of losslessness.

**Concrete fix:** derive one canonical unresolved-request collection from all eligible flat session records before tree limits or routine collapsing. Use it for Waiting on you, Gone quiet, badges, headers, ordering, and inspector navigation. Apply the three-day policy to requests consistently; retain old unresolved actions and full evidence. Count requests, or explicitly label a separate session count. Verify older runs, >20 ungrouped roots, >7-day sessions, multiple request kinds on one session, and tucked/newly reactivated work.

### R2-04 — major — Chat and Accept do not form a safe composer transaction

**Evidence:** `ChiefOfStaffPanel.swift:64–100,111–131,224–227`; `OrchestratorSender.swift:19–40,145–166,180–195`.

The transport lock covers Accepts only. Chat can navigate/paste while an Accept is awaiting WebKit, and the user can edit the composer. Insertion and Enter are separate evaluations; the second uses `includes(text)`, so an appended draft can pass the check and be sent without that draft's own send activation. URL equality is not document identity and does not detect a same-URL reload. Chat itself unconditionally calls `goHome`, which loads the configured session even if it is already open; there is no draft-preservation check before that load.

Readback is appropriately restricted to user-message selectors and excludes the editor, but it matches only a short marker anywhere in those elements. An optimistic local echo is sufficient for “Sent”; durable service acceptance, complete payload, and new message identity are not checked. The local WebKit fixture (`Tests/CommandCentrePolishTests.swift:363–401`) manufactures exactly that echo and cannot establish production delivery.

**Concrete fix:** give Chat, Accept, reload, and navigation one composer coordinator. Preserve existing drafts and avoid same-destination reloads. Capture conversation/document generation and a specific editor; abort on change. Validate the complete normalized composer text for exact equality and dispatch in the same page evaluation, aborting if any user text was added. Confirm a newly created user message in that conversation with the full expected payload/nonce. Distinguish “shown in conversation” from acknowledged delivery unless a real acknowledgment is available. Preserve unknown outcomes under R2-01; never retry a possible send to improve readback.

### R2-05 — major — Undo and failure recovery disappear with the card

**Evidence:** `OrchestratorSender.swift:73–80,105–142,146–153`; `WorkloadBoard.swift:229–253`; `CommandCentreView.swift:187,611–620`.

Undo exists only inside a visible card/inspector for five seconds. Changing area, scrolling away, or a refresh removing that item hides the only cancellation control while the shared sender continues. Closing the window does not cancel it. A queued Accept switches to `.sending` before acquiring the transport, so it cannot be undone even while waiting behind another operation. Missing/occupied editor, navigation failure before dispatch, and actual ambiguous delivery all collapse into `.unconfirmed`; every phase then prevents accepting again for the process lifetime. “Open the Orchestrator” is not recovery from a definite no-send.

**Concrete fix:** expose pending sends and Undo in a small root-level status surface and an accessible command, independent of card lifetime. Keep queued operations cancellable until the dispatch boundary; define closing the window to cancel unstarted work. Return structured outcomes: not attempted, dispatch unknown, confirmed, journal failure. Permit a deliberate retry only for proven not-attempted outcomes, after fixing the cause. Provide persistence-only recovery without another send.

### R2-06 — major — fixed panes make the minimum window unusable

**Evidence:** `CommandCentreView.swift:32–55,104–120`; `DesignTokens.swift:96–114`; `WorkloadBoard.swift:121–128,170`; screenshot pair `workload-*.jpg`.

There is no compact board layout: every open column is 300pt and the entire board scrolls horizontally. With Slack visible at 640pt, the 12pt divider and 320pt Slack minimum leave 308pt for the main area, before board insets. Opening the inspector removes Slack below 1100pt, but its 360pt width plus 8pt trailing inset leaves only 272pt at 640pt. At 1100pt all three panes are allowed: subtracting inspector/inset/divider leaves 720pt, typically just 360pt each for Slack and the main area. The breakpoint checks window width, not remaining usable work width.

**Concrete fix:** use a vertical status-section list when the main pane cannot hold useful columns. Budget panes from content width, including every inset/divider. Make detail a full-content view with Back at compact widths; permit side detail only when the main area retains at least 640pt. Give narrow Slack its own temporary full-content mode. Preserve scroll/selection on these transitions. Verify 640, 960, 1100, and 1280pt with Slack and detail toggled and long text; remove empty columns from the horizontal path.

### R2-07 — major — the nonmodal inspector has a modal click shield

**Evidence:** `CommandCentreView.swift:107,115,205–210`; `WorkloadBoard.swift:54–75,264–300`.

Transparent overlays cover the board and Slack while detail is open. A click anywhere there closes detail and consumes that click; selecting a neighboring card therefore requires dismissal followed by another click. This contradicts nonmodal browsing. The inspector focuses an otherwise invisible container, explicitly disables its focus effect, and does not restore the originating card on close. Data disappearance also closes it without a focus destination. Arrow handlers belong to the whole detail container rather than explicit previous/next controls.

**Concrete fix:** remove the full-pane click shields. Let card selection update detail in one activation, and let Slack retain normal interaction. Close through its button/Escape; if outside dismissal is retained, it must not swallow normal underlying actions. Track the originating stable card ID, restore visible focus on dismissal/removal, and give detail meaningful initial focus. Scope arrows to a browsing control; preserve normal scrolling/text-selection behavior elsewhere. Show a focus ring distinct from the selection border.

### R2-08 — major — keyboard and VoiceOver contracts remain incomplete

**Evidence:** `CommandCentreView.swift:73–76,109–114,187,256–262,275–302`; `Components.swift:3–44`; `WorkloadBoard.swift:191–218,247–258`.

Hidden persistent webviews are removed from pointer and accessibility access, which is good, but no tab/panel transition transfers or restores native first responder. Whether a hidden WKWebView keeps receiving typing/Enter needs a live check; the code provides no exclusion contract. Cmd-R falls back to reloading a visible web panel even when neither owns focus. The custom area selector is three independent buttons with no grouped native arrow-selection behavior. Repeated “Chat,” “Accept,” and “Open in Pulsar” actions lack contextual accessibility names. The Slack divider has only a drag gesture, with no keyboard resizing alternative.

**Concrete fix:** explicitly transfer focus out of hidden hosts and restore focus per area. Reload only the focused web panel; disable the command otherwise. Prefer a native toolbar segmented control, or implement its grouped keyboard semantics. Give request actions names including request/title and expose selection separately from focus. Add keyboard-accessible split presets or an adjustable separator. Verify Tab/Shift-Tab, area shortcuts, inspector close, native text selection, both web composers, and VoiceOver after every visibility transition. No invisible editor should receive Return.

### R2-09 — major — enabled text still fails contrast; status headings are artificially dimmed

**Evidence:** `DesignTokens.swift:12,20–28`; `Components.swift:61–67`; `WorkloadBoard.swift:149–155,201–202`; both Workload screenshots.

Calculated from the actual sRGB tokens and alpha composition: the selected light “Active” label (#6366F1 on its 8% tint over white) is **4.044670:1**; dark tertiary timestamps on a 6% filled card over #0A0A0B are **4.484812:1**. Both miss the specified 4.5:1. Light tertiary was repaired; dark card compositing was not. The primary white-on-#4F46E5 repair is sound.

Main column headings are disabled buttons solely because they are not foldable. The screenshots show the resulting muted Waiting on you/Moving/Stalled labels. These headings convey essential status; making a fake control disabled is not a good readability policy. No rendered heading ratio is claimed from the source because native disabled treatment is not specified there.

**Concrete fix:** introduce an accessible light accent-text token, such as #4F46E5, and use an opaque tertiary gray with comfortable margin in dark mode. Recalculate resolved card/chip/selected/hover backgrounds, not just white and black. Render nonfolding headers as text with explicit readable color, not disabled buttons. Keep true disabled actions distinguishable. Verify focused, inactive-window, Increase Contrast, and both appearance states using actual pixels.

### R2-10 — major — the Workload surface spends attention on furniture instead of decisions

**Evidence:** screenshot pair `workload-*.jpg`; `WorkloadBoard.swift:183–218,247–258`; `Components.swift:91–123`; Orbit `app/page.tsx:439,573`.

The title weight is clear, but every item becomes a similarly emphatic gray slab: uppercase request kind, title, up to two summary lines, filled section pill, repeated suggestion, and an equal-weight action row. The block/proposal pair repeats the session title and proposed flow. Empty summary content still leaves generous vertical separation on moving/stalled cards. At the captured scale, very few decisions fit vertically while a mostly empty Moving column gets equal real estate. Gray-on-gray chips inside gray cards reproduce Orbit's inline-code fill rather than its card surfaces. The blank space does not establish a useful priority.

**Concrete fix:** cut duplicated suggestion copy, redundant section pills, disabled Accepts, and permanently visible low-value external-link chrome. Use compact background-session rows and stronger hierarchy only for decisions requiring attention. Group section/time as plain metadata, retain one request summary, and make the actual next action explicit. Give evidence a clear detail affordance. Split cardSurface from controlFill using Orbit's real surfaces, and remove hover lift/near-black hover borders from ordinary inbox cards. Re-evaluate the compact vertical inbox before polishing kanban cosmetics.

### R2-11 — major — speech reflows the entire working surface

**Evidence:** `SpeakingStrip.swift:17–36,74–78`; `CommandCentreView.swift:59–70`; `SPEC.md:91`.

The quiet state is a 28pt minimum-height HStack. Speech adds a 48pt portrait, 12pt padding on each side, and unlimited vertically fixed transcript text inside that same layout. Because this strip is a sibling above the main GeometryReader, it grows the parent row and moves/shrinks all content. A long utterance can occupy many lines. This directly violates the adopted “overlay, not a reflow” resolution. The quiet screenshots cannot demonstrate the failure; the layout path does.

**Concrete fix:** keep the owner's slim strip, reserve its height, and present expanded speaker/transcript content in an overlay outside layout flow. Bound the preview and offer full transcript in the existing history popover. Speech start/end must leave card hit targets, chat scroll, and keyboard focus fixed. Verify a long utterance while reading and while activating a card, with Reduce Motion both on and off.

### R2-12 — major — Map duplicates information without providing a useful way into work

**Evidence:** screenshot pair `map-*.jpg`; `MapConstellation.swift:70–101,211–221,236–253`; `CommandCentreView.swift:98–99,269–272`.

The single-session Map is mostly empty space around a large portrait/title, a truncated session card, and the same session repeated in a side list. The “90 sessions · 1 firing · 1 stalled” line appears at both top and bottom; “1 active” and “Active sessions” repeat the visible subset again. The Canvas has no hit targets, and the supposedly equivalent list contains text only: neither opens the session, evidence, or inspector. The list omits last-hop time/direction and defaults unknown detail to “Working,” which implies a status not established by the data. VoiceOver gets that inert list while the entire visualization is hidden.

**Concrete fix:** retain the approved ambient core and real-hop weighting, but cut duplicate statistics and redundant decorative labels. Make the session list the useful foundation: stable buttons/links, actual status or “Status unavailable,” last activity/hop time and direction, and access to the same details as Workload. Add stable native node controls if the diagram earns its space. Adapt or collapse the 220pt side list at small widths. If the constellation cannot beat that list at identifying a routed session and opening its evidence, cut the constellation while retaining the routing list.

### R2-13 — major — visibility pausing exists, but rendering and polling have no bounded budget

**Evidence:** `MapConstellation.swift:63–66,118–187,236–277`; `RoutingFlowView.swift:34–76,101–125`; `RoutingFlowReader.swift:165–172`; `AgentMapStore.swift:703–735`; `RecentTranscripts.swift:12–25`.

Map timeline pause covers `!visible` and Reduce Motion. `visible` tracks mounting and native window visibility, miniaturization, close, and occlusion; Map polling uses the same gate. Do not report an absent hidden-window pause or demand idle pausing against the owner's ambient-motion decision.

The remaining cost is substantial by construction: a requested 60Hz full Canvas redraw, text resolution and geometry each frame, per-node hop filtering, and event-membership searches. Targets/events have no rendering cap; four loop slots per node are not a global packet cap, and each packet draws up to seven tail dots. Meanwhile Map has its own metadata reader every three seconds in addition to the store's five-second reader/daemon/probe cycle. Those readers have separate caches; RecentTranscripts can rescan the full project tree every four seconds. The store deliberately continues after window close for badges, so stopping all background polling would be wrong. No CPU measurement is claimed.

**Concrete fix:** request at most 30Hz for the ambient Map; precompute stable geometry, labels, recent-hop counts, and event lookups outside the frame closure. Cap visible nodes and total animated packets with a clear overflow route. Share metadata snapshots/cache with the store instead of rebuilding them separately, publish only meaningful changes, and use a cheaper/adaptive background badge refresh. Check app-hide as well as occlusion in runtime verification. Profile a release build with both web panels loaded and many sessions; verify zero Map animation/poll wakeups while paused and a defined foreground frame budget. Simplify the drawing if it misses the budget.

### R2-14 — major — refresh failures can erase work or impersonate an empty board

**Evidence:** `AgentMapStore.swift:324–342,726–735,776–781`; `CommandCentreView.swift:93–96`; `WorkloadBoard.swift:139–170`; `RoutingFlowReader.swift:242–274`; `RoutingFlowView.swift:23–28`.

The store replaces its last snapshot wholesale. An unavailable directory becomes an empty filename list, and unreadable records are silently skipped, so partial source failure can reduce counts without a stale/error indication. A top-level error replaces Workload with a full error surface rather than retaining known requests. A genuine zero or unmatched filter leaves headings/blank space without explaining it. The Map clears a transcript-failure reason whenever any targets remain, concealing the difference between active sessions and known routing history.

**Concrete fix:** retain the last good snapshot and timestamp while refreshing. Distinguish unavailable source, partial read, no sessions, nothing waiting, and no filter matches; show a compact reason and targeted Retry/Setup/Clear filter action. Preserve inspectable evidence and selection during a transient failure, and mark old data stale instead of silently shrinking the inbox. Show Map routing freshness separately from running-session membership. Announce meaningful loading/error transitions once for assistive technology.

### R2-15 — minor — Reduce Motion has one unguarded native-content transition

**Evidence:** `CommandCentreView.swift:219–230`; compare guarded motion in `Components.swift:53–72,109–123`.

The divider grip fades through `.transition(.opacity)` and an unconditional animation, despite the spec's all-motion-off rule. The principal Map timeline and card press/hover effects do consult Reduce Motion; this is a bounded inconsistency, not evidence that all reduced-motion handling is broken.

**Concrete fix:** use the shared motion helper with the environment's Reduce Motion value for the divider, including its opacity transition. Verify switching the preference while the divider is hovered and while Map is already visible.

### R2-16 — minor — small source/spec mismatches are becoming parallel design systems

**Evidence:** `DesignTokens.swift:38,98`; `Components.swift:28–32`; `PanelSkin.swift:70–72`; `SPEC.md:37,57,61,67,88`.

Detail is 360pt instead of the specified 420pt; the segmented accent underline appears in light as well as dark; `raisedSurface` aliases translucent fill while `raised` means the actual raised surface; web panels force system typography despite the content-font skin contract. These are smaller than the layout and delivery defects, but make future fixes ambiguous. R1 resolutions did not explicitly adopt all R1 replacements, so unadopted advice should not be mislabeled a spec violation.

**Concrete fix:** after resolving responsive sizing, choose one canonical inspector width and update the spec or implementation explicitly. Keep selection treatment consistent across the documented appearances. Rename surface aliases by role, and decide/document native/service/content typography boundaries. Preserve the working registered-font fallback; do not reopen WOFF2 feasibility merely because R1 originally questioned it.

## Fix list — priority order

1. **R2-01:** journal dispatch intent durably; reconcile unknown delivery across restart and fail closed on ledger errors.
2. **R2-02:** bind Accept to the exact typed request/action; cut it from unrelated questions/reviews and deduplicate the underlying action.
3. **R2-03:** build the lossless canonical request collection before tree collapsing/limits; derive all inbox counts and navigation from it.
4. **R2-04:** coordinate Chat/navigation/Accept, preserve drafts, require exact payload/document identity, and qualify readback honestly.
5. **R2-06/R2-07:** make Workload/detail responsive and genuinely nonmodal; remove click shields and restore visible focus.
6. **R2-05:** make Undo independent of card visibility; keep queued sends cancellable and distinguish no-send from unknown outcomes.
7. **R2-08:** finish native keyboard/VoiceOver semantics, hidden-webview focus transfer, and focused-panel reload behavior.
8. **R2-09:** repair enabled accent/tertiary contrast and replace disabled-button status headings with readable text.
9. **R2-11:** keep the 28pt speaking strip but expand through a bounded overlay without reflow.
10. **R2-10:** cut repeated suggestion/section/action furniture; use compact background rows and Orbit's actual card surfaces.
11. **R2-14:** retain last-good work, expose stale/partial reads, and implement meaningful zero/filter/error states.
12. **R2-12:** make the routing list actionable and truthful; remove duplicate statistics, then require the constellation to earn its space.
13. **R2-13:** bound the Map at 30Hz with cached geometry and global packet/node limits; share polling metadata and profile visibility transitions.
14. **R2-15:** close the divider's Reduce Motion gap.
15. **R2-16:** reconcile inspector width, selection appearances, surface aliases, and typography boundaries in the spec.

**Verdict: BLOCK.** The rebuild has a clearer three-area shell, but it does not yet meet the “10x better” bar: action identity and durable send safety are incomplete, requests remain hidden by presentation limits, and the screenshots still spend too much space on repeated gray furniture. Resolve the blocks and core interaction/accessibility defects before polishing motion. Sign-off needs the same seeded tasks on 30 Nov and this build: find every request, inspect evidence, Chat without sending, Accept once, Undo, recover from uncertain delivery/restart, navigate by keyboard/VoiceOver, and retain context during refresh and speech. Capture both appearances at compact and normal widths with Slack/detail. Until those tasks pass with no lost requests or duplicate actions, visual resemblance to Orbit is insufficient.
