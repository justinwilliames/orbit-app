# HARDENING R1 — adversarial design review

Reviewed 2026-12-01. Scope: `design/spec/SPEC.md`, unchanged, against get-orbit source, the supplied macOS navigation research, and the requested Linear/Things quality bar. **21 findings: 3 block, 16 major, 2 minor.** “Block” prevents accepting the spec for implementation; “major” materially harms task completion, platform behavior, or fidelity; “minor” weakens consistency or traceability.

This is a source review, with calculated contrast, not a rendered UI assessment or a measured performance benchmark. No claim that the result is already “10x” better is defensible. Line numbers below refer to the original 82-line SPEC.md. Each finding gives an exact quoted anchor and paste-ready replacement; coordinated replacements are identified by finding ID.

Evidence read: get-orbit `app/globals.css`, `app/page.tsx`, and `components/nav.tsx` in full; Pulsar `design/navigation-research.md` and `design/spec/get-orbit-visual-study.md`; selected current Swift implementation. Orbit's comments sometimes disagree with live JSX: use the rendered code path as precedent, not a keyframe's mere existence.

## 1. Engineering feasibility — SwiftUI / AppKit

### E1 — major — the toolbar needs a native implementation and overflow contract

**Spec L51:** “A unified toolbar with the window's own title area.” **L57:** “**SegmentedNav:** 28pt tall, radius 8, fill track; selected segment raised (surface plus border plus a 1px accent underline in dark). 200ms curve.”

Feasible, but this combines system chrome with a web-style replacement for a system control. Current `CommandCentreView.swift:903–915` constructs a plain NSWindow and hosts SwiftUI; attaching another content HStack would retain the existing chrome problem. The research explicitly calls for system toolbar material, reduced custom tint, and menu equivalents (`navigation-research.md:19–31,69,80`). Its segmented-control choice is a reasoned platform compromise, not an unqualified HIG mandate. Center placement also cannot mean unconditional geometric centering at every width.

**Replace L51 and L57 with:**

> Install one NSToolbar on the existing NSWindow and use the unified toolbar style. Keep the system title and traffic lights; set the title to the selected area. Host one native single-selection NSSegmentedControl for Orchestrator, Workload, Map, with a stable-width Workload count suffix. Keep native segment selection, keyboard behavior, focus, sizing and toolbar material; remove the custom track, underline and segment animation. Use deployment-compatible toolbar APIs: the app currently targets macOS 14. Prefer centering when space permits. On collision, remove the decorative leading mark, then overflow secondary toolbar commands; keep the area labels reachable and provide every toolbar action in menus. Do not add a second title row.

Apple's [NSToolbar documentation](https://developer.apple.com/documentation/appkit/nstoolbar/) supports centered custom items; its older singular [centeredItemIdentifier API](https://developer.apple.com/documentation/appkit/nstoolbar/centereditemidentifier) is now deprecated. Availability must be checked against macOS 14 before choosing an API.

### E2 — block — the minimum-width arithmetic is impossible

**Spec L48:** “Window minimum 640pt. Content inset 20pt. The Slack panel is a right column (default 50/50, at least 320pt each).”

Two 320pt panes plus 40pt of insets already require 680pt, before a divider. A 420pt detail surface makes the collision worse. Four kanban columns are also unusable in a 320pt remainder. Neither “minimum 640” nor a 50/50 default solves the actual workload.

**Replace L48 with:**

> Minimum content size is 640 × 520pt. Use 20pt content insets. Show Slack beside the main area only at content widths of at least 1001pt: 640pt main area + 320pt Slack + 1pt divider + 40pt outer insets. Initially allocate Slack 360pt where space allows; preserve user resizing within those minimums. Below the threshold, Slack replaces the main content temporarily, with an explicit Back to [area] command, retaining both panel models. Reflow Workload into one vertical list with status sections below 960pt of main-area width; permit columns only when each has at least 240pt. Never require horizontal scrolling to reach Waiting on you. The card detail view follows U2 and never adds a third side column.

These are proposed acceptance dimensions, not measurements of the unbuilt design; verify them with real toolbar labels and text scaling.

### E3 — major — vendored WOFF2 does not specify a native font delivery path

**Spec L37:** “Fonts are Inter (UI), Bricolage Grotesque 500 (display: screen titles and the Map core label) and JetBrains Mono (ids, counts in tables). All three are Google Fonts families under the SIL OFL 1.1. Bundle them with the licence in THIRD-PARTY-NOTICES. Until a licence file is verified from the upstream repo, fall back to the system font and log it.”

Orbit's actual font files are WOFF2 (`get-orbit-visual-study.md:45–50`). A browser loading them is not proof of successful NSFont/Core Text registration. The display family metadata is unusual, so hard-coding its marketing family name can silently fall back. A runtime license fallback also turns the brand type system into an unresolved shipping condition.

**Replace L37 with:**

> Obtain version-pinned native TTF/OTF builds of Inter, Bricolage Grotesque Medium 500, and JetBrains Mono from their upstream releases, matching Orbit's weight and optical-size appearance. Verify and bundle the license belonging to each shipped binary before release. Do not assume Orbit's WOFF2 files register as native fonts. Register the bundled native fonts at process scope through Core Text before building views; use their inspected PostScript names and verify the resolved face and weight on macOS 14 and the latest supported macOS. Use SF Pro / system monospaced as explicit failure fallbacks and record registration failures. Use system typography in native toolbar, menu and Form controls; apply brand faces to authored content. Convert tracking from em to points: display −0.44pt at 22pt; title −0.15pt at 15pt; eyebrow +1.32pt at 11pt. Body line-height 1.5 means a 19.5pt baseline rhythm at 13pt, not lineSpacing(1.5).

Apple documents native font packaging and PostScript-name resolution in [Applying custom fonts to text](https://developer.apple.com/documentation/swiftui/applying-custom-fonts-to-text), and lists native font formats in [Configuring custom fonts](https://developer.apple.com/documentation/xcode/configuring-custom-fonts/). This recommendation avoids depending on unverified WOFF2 registration; it does not claim a measured registration failure.

### E4 — major — one Canvas is not a performance budget or an interactive node model

**Spec L75:** “The renderer is a single `TimelineView(.animation)` plus `Canvas`, paused when the tab isn't visible or the window is hidden, and static under Reduce Motion.”

A single immediate-mode canvas still redraws its scene on every scheduled tick. Text, layout, glow filters and unbounded particles can dominate cost. Current `RoutingFlowView.swift:176,187` already caps targets at 12 and caps animation at 30Hz, pausing without pulses; the spec could regress that. Canvas symbols do not become independently accessible or interactive views. See Apple's [Canvas](https://developer.apple.com/documentation/swiftui/canvas) and [TimelineView](https://developer.apple.com/documentation/swiftui/timelineview) documentation.

**Replace that renderer sentence in L75 with:**

> Canvas draws edges and actual-hop packets only. Render session nodes as stable, identifiable SwiftUI controls above it; use the same geometry snapshot for drawing, hit testing and keyboard order. Compute layout and text outside the animation closure and update them only when data or viewport changes. Animate at a maximum requested 30Hz, with at most 12 visible nodes and 24 concurrent packets; expose overflow as “N more sessions” opening Workload. Stop the timeline when no packets are active, Map is not selected, the window is closed, miniaturized or fully occluded, the app is hidden, or Reduce Motion is enabled. Refresh static content on data changes. Profile a release build with both web panels loaded on the minimum supported reference Mac; target p95 frame work under 8ms and no Map animation wakeups while paused. If the budget fails, simplify rendering before increasing the cap.

Performance numbers are proposed gates. The actual-hop-only behavior is specified in B1.

### E5 — major — mounting, login persistence, process survival and theming are different contracts

**Spec L67:** “the claude.ai panel fills the content area; skinned to the tokens (fonts, surface, border). It stays mounted across area switches.” **L71:** “the skin maps Slack's top bar to surface tokens; the one-pane overlay keeps Slack's own theme colour.”

Persistent ownership is feasible and partially implemented: `ChiefOfStaffPanel.swift:24–47` already retains a model and a separate persistent website data store. It does not guarantee a surviving web content process or draft recovery after termination. Keeping hidden views in an opacity-zero stack can leave them in focus and accessibility navigation. Third-party DOM skins are brittle and their text contrast is not controlled by native tokens.

**Replace L67 and L71 with:**

> Keep one long-lived main WKWebView model per service and separate persistent website data stores. Area switches reuse the same webview identity without reloading, preserving navigation, scroll and in-process drafts. Mount it in only one host at a time; remove inactive hosts from focus, hit testing and the accessibility tree. Handle navigation errors, expired sign-in and webContentProcessDidTerminate with an explicit recovery surface and Reload action; do not promise drafts survive process termination or reload automatically over an unsent draft. Cmd-R follows U3. Theme native container chrome first. Apply optional DOM styling only within known service content, preserve service semantics and text scaling, never restyle authentication pages, and fail back to the service's intact theme when selectors change. Provide “Use service appearance” and “Open in browser” recovery actions. Validate both services separately in both modes; native token contrast does not certify embedded content.

WebKit explicitly exposes [content-process termination](https://developer.apple.com/documentation/webkit/wknavigationdelegate/webviewwebcontentprocessdidterminate(_:)); “persistent” is not a process-lifetime guarantee.

## 2. UX / IA — make the inbox the product

### U1 — block — deleting Needs you without preserving its item model loses work

**Spec L9:** “Three areas: Orchestrator, Workload, Map. Settings is a sheet. Slack is a toggleable side panel. Home and Needs you are gone.” **L68:** “the kanban columns are Waiting on you · Moving · Stalled · Idle, then folded Done / Gone quiet / Tucked away.”

Three peers are a reasonable reduction. But “first kanban column” is weaker than “inbox.” Current `AgentMapStore.swift:133–166` includes questions, blocks, proposals and open PRs, sorts by urgency then oldest first, and has a separate quiet-needs collection. Deduplicating sessions can conceal multiple unresolved items; excluding old or tucked sessions can make a badge lie. The spec never defines whether the badge counts sessions or actions, what opens first, or what survives Home's removal.

**Replace L9 and the Workload structure clause of L68 with:**

> Keep three areas: Orchestrator for conversation, Workload for decisions and session progress, Map for observed routing. New installs open Workload; restore the last area thereafter. Workload begins with an expanded, vertically readable Waiting on you inbox containing every unresolved question, block, proposal and review item, including quiet or tucked sessions. Give each item a stable ID and a concrete requested action; a session may contain multiple items. Sort by urgency then oldest request first. The Workload badge counts unresolved items from that same collection; zero hides the visual badge and remains announced as “0 waiting.” Below the inbox, group other sessions into Moving, Stalled, Idle and collapsed Done / Gone quiet / Tucked away. Hide empty background groups and preserve expansion, scroll, selection and filters. Consolidate the current needs and quietNeeds sources without losing open items. Before deleting Home or Needs you, map each existing actionable entry point to Workload, Orchestrator or Setup and verify the migration.

### U2 — major — a trailing browsing drawer is an inspector, not a macOS sheet

**Spec L61:** “**Sheet (card detail):** raised, radius 16, shadow, 420pt wide from the trailing edge. Esc or click outside closes it. Arrow keys move between cards.”

This conflates modality, inspector placement and popover dismissal. Clicking neighboring cards and using arrows describe repeated browsing, not a brief modal task. Apple says macOS sheets are modal and should not navigate app content; see [Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets).

**Replace L61 with:**

> Card detail is a nonmodal inspector with a target width of 420pt. It shows the full request, evidence or artifact links, latest activity time, session context and the applicable action. It replaces Slack while open. Use a side column only when the main area retains 640pt; at smaller widths use a full-content detail view with Back to Workload and preserved list position. Selecting another card updates detail. Escape and the visible Close control dismiss it and restore focus to the originating card or its nearest surviving neighbor. Outside clicks select or focus underlying content rather than silently dismissing detail. Draft edits persist per item. Reserve native modal sheets for Settings and short tasks, with explicit dismissal controls.

### U3 — major — shortcuts have no responder, focus or menu model

**Spec L52:** “Cmd-1/2/3 switch areas; Cmd-\\ toggles Slack; Cmd-, opens Settings; Cmd-R reloads the visible web panel.” **L61:** “Arrow keys move between cards.”

When Slack and Claude are both visible, “the visible panel” has two answers. Global arrow interception would break web editors, text fields, menu navigation and VoiceOver. Menu equivalents are explicitly required in the supplied research. Orbit's nav already handles focus-out and Escape locally (`nav.tsx:349–365`), not as an unrestricted app-wide key sink.

**Replace L52 and the arrow-key sentence in L61 with:**

> Provide View menu commands for Cmd-1/2/3 area selection and Cmd-\\ Show/Hide Slack, Pulsar menu Settings… with Cmd-,, and a Voice menu command matching its toolbar state. Show shortcuts in tooltips. Cmd-R reloads only the web panel that owns first responder and is disabled otherwise. Preserve standard editing and service shortcuts; route unmodified keys to the focused control. Within a focused Workload list, Up/Down select previous/next items, Return opens detail, and Tab/Shift-Tab reach explicit actions in visual order. Within the area selector, use native arrow selection. Inside detail, text fields and webviews keep their normal arrow behavior; offer explicit Previous/Next controls for card browsing. Escape dismisses the nearest owned transient surface. Restore per-area focus after switching. Test all commands with each web panel focused.

### U4 — major — “one line” states erase recovery context

**Spec L62:** “**Empty state:** one line of text in textSecondary plus one action. No illustrations.” **L63:** “**Loading state:** a skeleton of the real layout (fill blocks), not a spinner. Error: one line plus Retry.”

Empty can mean success, no setup, a filter with no matches, or a failed data source. A skeleton of Slack or Claude's unknown DOM cannot truthfully mirror their next layout. Refresh should not blank out known work. The current build already distinguishes loading and error; changing their shape alone is not a substantial improvement.

**Replace L62–63 with:**

> Define distinct initial, empty, filtered, refreshing, stale, offline, signed-out and failed states. Waiting on you at zero says “Nothing waiting on you” and keeps background work visible; it needs no filler action. A first-run empty Workload offers “Open Setup”; a filtered empty result offers “Clear filters”; an empty Map says “No routing activity in the last 10 minutes” with “Open Workload.” Show static native-layout skeletons only during the first native data load, preserving layout size and hiding skeleton shapes from accessibility. For web panels, show a named loading status or native progress indicator; do not invent a third-party layout. During refresh retain last good data with “Updated [time]”; on failure add the source, a useful reason and Retry or Sign in. Announce one loading/completion/error status without repeatedly announcing refreshes.

### U5 — major — the speaking strip steals space and shifts the reading target

**Spec L54:** “The speaking strip lives under the toolbar as a 28pt line, slim when quiet. When a drone speaks it expands to its portrait, name and role, and the line.”

It is unclear whether “line” is a transcript, waveform or divider. Expansion shifts chat and inbox content just as the user is reading or clicking it. A permanently quiet 28pt row spends scarce vertical space on absence. Multiple speakers, truncation, replay and interruption are undefined.

**Replace L54 with:**

> Remove the persistent quiet speaking row. The toolbar Voice control reports Off, Ready or Speaking without changing toolbar width. On speech start, show a compact overlay at the bottom of the main content, outside its scroll layout: speaker name, one readable transcript preview, Stop, and Show transcript. A portrait is optional and decorative; omit the role unless it disambiguates speakers. Do not move existing content or focus. Queue utterances in order, replace the preview at utterance boundaries, and expose the full current transcript in a user-opened, scrollable view. Let the user disable spoken audio independently of transcripts. Clear the temporary overlay on completion; preserve the transcript until the next utterance. Do not animate overlay appearance under Reduce Motion.

### U6 — major — “Accept” is ambiguous and essential actions appear too late

**Spec L68:** “actions (Chat, Accept) as secondary buttons that appear on hover or focus and are always visible on Waiting on you. Click opens the detail sheet.”

Accept might approve a proposal, merge code, dismiss a request or merely paste context. The current `ChiefOfStaffPanel.swift:63–106` “accept” path copies/pastes context into the Orchestrator; it does not demonstrate completion of those other actions. Generic equal-weight buttons are weak hierarchy, and treating a clickable card as one encompassing button creates nested-action problems.

**Replace the card/action clause in L68 with:**

> Each item shows its requested decision, full meaningful title, latest summary and age. Use a distinct detail-opening control and sibling action controls, never nested buttons. Keep the task's primary action visible at rest and keyboard reachable; expose secondary commands through a visible More menu. Label actions by their actual effect: “Reply in chat,” “Review proposal,” “Open pull request,” or “Send context to Orchestrator.” Sending context prepares the composer and does not resolve the inbox item. Resolve an item only after its underlying request is completed or explicitly dismissed; show the result and Undo where reversible. Disable duplicate submission while pending and preserve the item with a specific retryable error if the operation fails. A plain card-body click selects detail without invoking any task action.

## 3. Accessibility — calculated evidence, not an AA assertion

### A1 — block — the token set demonstrably fails its own text contrast promise

**Spec L21–29:** “text | black 90% | white 93%”; “textSecondary | black 70% | white 75%”; “textTertiary | black 50% | white 45%”; “accent | #6366F1 | #818CF8”; “accentStrong | #4F46E5 | #6366F1”; “attention | #B45309 | #F59E0B”; “done | #047857 | #10B981”; “danger | #B91C1C | #F87171”. **L58:** “primary (accent fill, white text”. **L79:** “Text contrast AA (4.5:1) in both modes, computed.”

The table below computes all eight candidate text colors plus the explicit white button label against every specified opaque surface, fill/tint on each parent, plausible nested card/chip states, both glow endpoints, and both saturated button backgrounds. It exposes policy gaps as well as definite failures: white is not intended as text on white, and semantic colors are specified primarily as dots. Such unused combinations should be prohibited, not counted as rendered failures. Definite rendered failures include light tertiary labels and the primary button in both modes.

Method: alpha-composite encoded sRGB channels over the actual parent, without intermediate 8-bit rounding; linearize each resulting channel with c/12.92 for c ≤ 0.04045, otherwise ((c+0.055)/1.055)^2.4; luminance = 0.2126R + 0.7152G + 0.0722B; ratio = (lighter+0.05)/(darker+0.05). Report two decimals; **F** marks an unrounded value below 4.5. A rounded 4.50 can still fail: light attention on F/S is approximately 4.496; dark tertiary on S is approximately 4.501 and barely passes. Use unrounded values, never a rounded pass gate. This follows the [W3C contrast method](https://www.w3.org/WAI/WCAG21/Understanding/contrast-minimum.html). All specified small UI text is evaluated at 4.5:1; no large-type exemption is used.

Background key: S = surface, A = surfaceAlt, R = raised. F = black 5% in light / white 6% in dark over the parent; T = mode-specific accent 8% / 10% over the parent. FF = filled chip on filled card; TF = tinted selection on filled card. G12/A and G20/A = accent glow at 12% and 20% over the Map's surfaceAlt. Ratios on actual intermediate glow pixels vary; endpoint rows are diagnostics, not proof for text over an unspecified spatial gradient. The proposed replacement removes that gradient. Borders, focus strokes, shadows and traveling dots are not text backgrounds; their functional contrast is handled in A2. Hover lift changes position, not these ratios.


#### Light: original spec ratios

| Background | text | Secondary | Tertiary | accent | accentStrong | attention | done | danger | white |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| S | 17.49 | 8.52 | 3.98 **F** | 4.47 **F** | 6.29 | 5.02 | 5.48 | 6.47 | 1.00 **F** |
| A | 16.84 | 8.36 | 3.94 **F** | 4.28 **F** | 6.02 | 4.81 | 5.25 | 6.20 | 1.04 **F** |
| R | 17.49 | 8.52 | 3.98 **F** | 4.47 **F** | 6.29 | 5.02 | 5.48 | 6.47 | 1.00 **F** |
| F/S | 15.86 | 8.10 | 3.89 **F** | 4.00 **F** | 5.63 | 4.50 **F** | 4.91 | 5.79 | 1.12 **F** |
| F/A | 15.27 | 7.94 | 3.86 **F** | 3.83 **F** | 5.39 | 4.31 **F** | 4.71 | 5.55 | 1.17 **F** |
| F/R | 15.86 | 8.10 | 3.89 **F** | 4.00 **F** | 5.63 | 4.50 **F** | 4.91 | 5.79 | 1.12 **F** |
| T/S | 16.02 | 8.14 | 3.90 **F** | 4.04 **F** | 5.69 | 4.55 | 4.97 | 5.86 | 1.10 **F** |
| T/A | 15.45 | 7.99 | 3.87 **F** | 3.88 **F** | 5.46 | 4.36 **F** | 4.77 | 5.62 | 1.15 **F** |
| T/R | 16.02 | 8.14 | 3.90 **F** | 4.04 **F** | 5.69 | 4.55 | 4.97 | 5.86 | 1.10 **F** |
| FF/S | 14.38 | 7.69 | 3.80 **F** | 3.58 **F** | 5.04 | 4.03 **F** | 4.40 **F** | 5.19 | 1.25 **F** |
| FF/A | 13.85 | 7.53 | 3.76 **F** | 3.44 **F** | 4.84 | 3.86 **F** | 4.22 **F** | 4.98 | 1.30 **F** |
| FF/R | 14.38 | 7.69 | 3.80 **F** | 3.58 **F** | 5.04 | 4.03 **F** | 4.40 **F** | 5.19 | 1.25 **F** |
| TF/S | 14.58 | 7.75 | 3.81 **F** | 3.64 **F** | 5.12 | 4.09 **F** | 4.47 **F** | 5.27 | 1.23 **F** |
| TF/A | 14.06 | 7.59 | 3.78 **F** | 3.49 **F** | 4.92 | 3.93 **F** | 4.29 **F** | 5.06 | 1.28 **F** |
| TF/R | 14.58 | 7.75 | 3.81 **F** | 3.64 **F** | 5.12 | 4.09 **F** | 4.47 **F** | 5.27 | 1.23 **F** |
| G12/A | 14.78 | 7.80 | 3.83 **F** | 3.69 **F** | 5.20 | 4.15 **F** | 4.53 | 5.35 | 1.21 **F** |
| G20/A | 13.48 | 7.42 | 3.74 **F** | 3.33 **F** | 4.69 | 3.75 **F** | 4.09 **F** | 4.83 | 1.34 **F** |

#### Dark: original spec ratios

| Background | text | Secondary | Tertiary | accent | accentStrong | attention | done | danger | white |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| S | 17.03 | 11.08 | 4.50 | 6.63 | 4.43 **F** | 9.21 | 7.80 | 7.15 | 19.79 |
| A | 16.31 | 10.76 | 4.53 | 6.32 | 4.22 **F** | 8.78 | 7.44 | 6.82 | 18.86 |
| R | 15.89 | 10.56 | 4.52 | 6.15 | 4.11 **F** | 8.54 | 7.23 | 6.63 | 18.35 |
| F/S | 15.31 | 10.26 | 4.48 **F** | 5.91 | 3.95 **F** | 8.21 | 6.95 | 6.37 | 17.62 |
| F/A | 14.31 | 9.71 | 4.39 **F** | 5.50 | 3.67 **F** | 7.64 | 6.47 | 5.93 | 16.40 |
| F/R | 13.82 | 9.44 | 4.33 **F** | 5.30 | 3.54 **F** | 7.36 | 6.23 | 5.71 | 15.81 |
| T/S | 15.45 | 10.32 | 4.49 **F** | 5.96 | 3.98 **F** | 8.28 | 7.01 | 6.43 | 17.79 |
| T/A | 14.50 | 9.82 | 4.40 **F** | 5.58 | 3.73 **F** | 7.75 | 6.56 | 6.02 | 16.64 |
| T/R | 14.02 | 9.55 | 4.35 **F** | 5.38 | 3.60 **F** | 7.48 | 6.33 | 5.81 | 16.06 |
| FF/S | 13.16 | 9.06 | 4.24 **F** | 5.04 | 3.36 **F** | 6.99 | 5.92 | 5.43 | 15.02 |
| FF/A | 12.14 | 8.46 | 4.07 **F** | 4.63 | 3.09 **F** | 6.43 | 5.44 | 4.99 | 13.80 |
| FF/R | 11.67 | 8.18 | 3.99 **F** | 4.44 **F** | 2.96 **F** | 6.17 | 5.22 | 4.79 | 13.24 |
| TF/S | 13.42 | 9.21 | 4.27 **F** | 5.14 | 3.43 **F** | 7.14 | 6.04 | 5.54 | 15.33 |
| TF/A | 12.45 | 8.64 | 4.12 **F** | 4.75 | 3.17 **F** | 6.60 | 5.58 | 5.12 | 14.17 |
| TF/R | 11.98 | 8.36 | 4.04 **F** | 4.56 | 3.05 **F** | 6.34 | 5.37 | 4.92 | 13.62 |
| G12/A | 14.09 | 9.59 | 4.36 **F** | 5.41 | 3.61 **F** | 7.52 | 6.36 | 5.84 | 16.14 |
| G20/A | 12.39 | 8.60 | 4.10 **F** | 4.73 | 3.16 **F** | 6.57 | 5.56 | 5.10 | 14.10 |

#### Saturated button surfaces: original spec ratios

| Mode/background | text | Secondary | Tertiary | accent | accentStrong | attention | done | danger | white |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Light/accent | 4.39 **F** | 3.51 **F** | 2.50 **F** | 1.00 **F** | 1.41 **F** | 1.12 **F** | 1.23 **F** | 1.45 **F** | 4.47 **F** |
| Light/accentStrong | 3.17 **F** | 2.71 **F** | 2.12 **F** | 1.41 **F** | 1.00 **F** | 1.25 **F** | 1.15 **F** | 1.03 **F** | 6.29 |
| Dark/accent | 2.79 **F** | 2.34 **F** | 1.70 **F** | 1.00 **F** | 1.50 **F** | 1.39 **F** | 1.18 **F** | 1.08 **F** | 2.98 **F** |
| Dark/accentStrong | 4.10 **F** | 3.24 **F** | 2.10 **F** | 1.50 **F** | 1.00 **F** | 2.08 **F** | 1.76 **F** | 1.61 **F** | 4.47 **F** |

**Replace L23–29, the primary color clause in L58, and the contrast sentence in L79 with:**

> Use opaque tertiary text #595959 in light mode and #BDBDBD in dark mode. Keep the original text and textSecondary alphas. Retain #6366F1 / #818CF8 as brand swatches; use a separate accentText token #4F46E5 / #818CF8 for small links and labels. For colored text, use attentionText #92400E / #F59E0B, doneText #065F46 / #10B981, and dangerText #B91C1C / #F87171. Status labels normally use neutral text with a supplementary color dot. Primary buttons use #4F46E5 with opaque white labels in both modes; hover/pressed treatment must retain at least 4.5:1. Never apply whole-control opacity to enabled text. Permit text only on opaque surface, surfaceAlt or raised, or on one fill or one accentTint over one of those parents. Chips inside cards use the card background without another fill; never stack tint and fill under text. Remove Map glows. Saturated button fills permit only the explicit white button label. Keep text legible in inactive windows and Increase Contrast. Verify every allowed text/background/state pair with unrounded calculations and rendered pixel samples in both appearances before sign-off. Audit WKWebView content and native toolbar materials separately; neither has a deterministic color pair in this spec.

Across those nine permitted neutral/tinted backgrounds, calculated worst-case revised ratios are:

| Revised foreground | Light minimum | Dark minimum |
|---|---:|---:|
| textTertiary | 6.01 | 8.41 |
| accentText | 5.39 | 5.30 |
| attentionText | 6.08 | 7.36 |
| doneText | 6.59 | 6.23 |
| dangerText | 5.55 | 5.71 |
| primary white on #4F46E5 | 6.29 | 6.29 |

The remaining text/textSecondary rows already pass on those permitted backgrounds. The new foreground tokens are intentional accessibility extensions of Orbit, not falsely attributed original values. Unknown service-theme backgrounds, system material, unspecified section colors and unlisted disabled/error/hover treatments have **no computable ratio from the spec**. They need explicit resolved values or rendered checks; inventing ratios would be dishonest. This unresolved coverage is part of A1's block.

### A2 — major — the selection ring is too faint and focus is not specified as behavior

**Spec L30:** “focusRing | 2px accent, 2px offset | same”. **L60:** “selected shows a 2px accent ring at 40%”. **L79:** “Focus ring on every control.”

A 40% accent ring on surface has only **1.70:1 light** and **1.95:1 dark** contrast. A selection indicator is not a substitute for keyboard focus. The raw accent ring can also vanish against an accent-filled button unless its offset reveals a contrasting surface. Subtle borders need not all reach 3:1, but a boundary that alone identifies a control or state does. See [W3C non-text contrast](https://www.w3.org/WAI/WCAG21/Understanding/non-text-contrast.html).

**Replace L30, the selected clause of L60, and the focus sentence of L79 with:**

> Use native focus appearance in toolbar and Form controls. In custom content, render a fully opaque 2pt focus outline using accentText, with a 2pt opaque surface-colored separation from the control; keep it unclipped and visible above adjacent content. Verify at least 3:1 against the actual neighboring colors in both modes and Increase Contrast. Show selection separately with an opaque accentText edge or checkmark plus selected accessibility state; remove the 40% ring as the sole selected-state cue. Tab order follows visible reading order. Show focus on keyboard interaction, retain it during data refresh, and restore it after closing transient views. Focused card actions remain visible and hit regions do not overlap.

### A3 — major — icon tooltips do not make the Map, badges or card actions accessible

**Spec L69:** “**Map:** a live constellation”. **L79:** “Every icon-only control has a label and a tooltip.”

There is no role, value, grouping, navigation order or announcement policy for most of the application. A Canvas can be visually rich and VoiceOver-empty. A raw session ID is not a useful node name. Hidden persistent web panels must not leave duplicate elements reachable.

**Replace the label sentence in L79 with:**

> Native controls retain their native accessibility roles. Expose the area selector as “Area” with selected area and per-segment label; Workload's value includes “N items waiting on you.” Voice is a toggle with its current state; Slack is “Show Slack” or “Hide Slack” with expanded state and “N unread” or “Unread messages” when only a boolean is known. Cards announce title, project/section, textual status, requested action and last activity, and provide separately named action controls such as “Review proposal for [title].” Disclosure controls announce expanded/collapsed. Map session controls announce “[name], [status], last activity [time]” and open the same detail as Workload. Hide paths, packets, decorative portraits and marks from VoiceOver. Offer a “List of active sessions” with the same information and actions as the Map, using stable order and IDs. Announce actual status changes once without announcing every animation frame. Remove inactive web panels from accessibility navigation. Test with VoiceOver and Accessibility Inspector, including no-data and disconnected states.

Use E4's native node overlay; Apple's [Canvas documentation](https://developer.apple.com/documentation/swiftui/canvas) explicitly excludes per-element accessibility, and its [accessibility modifiers](https://developer.apple.com/documentation/swiftui/view-accessibility) provide semantic labeling and synthetic children when needed.

### A4 — major — “static under Reduce Motion” leaves the animation clock and speech unspecified

**Spec L8:** “Reduce Motion turns all of it off.” **L75:** “static under Reduce Motion.”

Freezing packet positions while leaving a timeline running still burns resources, and a static packet is an ambiguous event signal. Disabling motion is distinct from disabling useful state updates. Reduced transparency, speech and VoiceOver overlap also need a policy.

**Replace the Reduce Motion clauses in L8 and L75 with:**

> Observe accessibilityReduceMotion at runtime. When enabled, remove hover lift, press scale, spatial transitions, staggers, rotation, traveling packets and pulses; stop their timelines and present changes immediately. Keep current statuses, timestamps and counts updating from data. For a hop, update a textual “Last hop [time]” record rather than freezing a dot mid-route. In web panels, preserve or propagate prefers-reduced-motion and do not inject animations. Honor Reduce Transparency and Increase Contrast with opaque native surfaces and verified foregrounds. Speech remains an independent preference. When VoiceOver is active, suppress unsolicited app speech by default; allow deliberate playback without repeatedly announcing the same transcript.

### A5 — major — fixed microtype and fixed heights have no larger-text fallback

**Spec L42–45:** “body | Inter | 13 / 400, line 1.5”; “label | Inter | 12 / 500”; “eyebrow | Inter | 11 / 600 uppercase”; “mono | JetBrains Mono | 11 / 500”. **L58:** “28pt tall; label style.”

These sizes may be acceptable defaults for a desktop utility; they are not a resizing strategy. Repeated uppercase 11pt status headers and single-line summaries create scanning and truncation problems. A uniform 28pt frame can clip text once users request larger content. “10x better” cannot mean thinner and smaller.

**Insert after L45 and replace the final sizing clause of L58 with:**

> Treat the type table as default content sizes, not fixed clipping heights. Use system control sizing for native controls; custom buttons have a minimum 28pt height and expand with their labels. Provide content text scaling from 100% to 150%, preserve service text zoom separately, and scale spacing with content size. Use sentence-case section headings for frequently scanned status groups; reserve the eyebrow style for occasional metadata. At larger sizes, wrap titles and request text, reflow Workload to a vertical list, and use U2's full-content detail view. Show full truncated content through detail, not tooltip alone. Verify keyboard and pointer targets, 150% text, long names and localized labels at the minimum window size without clipped actions.

This is a proposed explicit macOS content-size option; it does not assume iOS Dynamic Type behavior automatically applies to the existing macOS 14 app.

## 4. Brand fidelity — cut weak ideas before polishing them

### B1 — major — the Map is decorative theater and fabricates activity

**Spec L75:** “with a slow 60s rotation of its ring”; “a soft radial glow in accent at 12–20%”; “in staggered loops, with more packets for sessions with more recent hops.”

The loop is the worst idea in the spec: it implies work is flowing while no new event may have occurred. The glow violates “Nothing is decorative” in L6. Orbit's actual nav explicitly rejected continuous rotation because it left the mark crooked (`nav.tsx:223–232`); the keyframe remains in CSS but is not used there. Orbit's homepage also removed a 3D orbit diagram for failing to explain anything (`page.tsx:143–147`). Repeating “constellation” does not create useful product identity.

**Replace the visual/event clause of L75 with:**

> Map is a stable view of observed routing, not an ambient screensaver. The center is labeled Orchestrator, matching the area name. Remove the rotating ring, radial glow, looping packets and hop-volume decoration. Keep node positions stable between updates, with monochrome paths and textual statuses. An actual uniquely identified hop may animate one directional packet once; historical replay is explicitly labeled “Replay” and initiated by the user. Show last activity time, data freshness and a simple count of visible / total active sessions. At ten minutes of inactivity, remove a nonrunning node without moving focused content; offer Workload for complete history. If the Map cannot answer “Which session received this request, and when?” more quickly than a list in review, cut its visualization from R1 and retain a routing event list.

### B2 — major — the card palette copies inline code rather than Orbit's real cards

**Spec L18:** “fill (cards, chips) | black 5% | white 6% | globals.css:265-266”. **L60:** “**Card:** radius 12, fill, border; hover lift of 1px plus border to borderStrong”.

The cited CSS is `.prose-orbit code`, not a card system. Orbit's actual homepage cards use white in light mode and white at 2% in dark mode (`page.tsx:439,573`), with quieter borders. A near-black border on every hovered card borrows a comparison-panel emphasis (`page.tsx:450`) and applies it indiscriminately. The result is generic gray tiles with noisy outlines.

**Replace L18 and the card-surface/hover clause of L60 with:**

> Split surface roles: cardSurface is #FFFFFF in light mode and white 2% over surfaceAlt in dark mode, matching Orbit's homepage cards; controlFill remains black 5% / white 6% for compact controls. Cards do not inherit inline-code fill. Use one quiet border and whitespace to group content. Card hover changes a restrained border or background without lifting the row or changing layout; reserve strong border treatment for a genuinely emphasized item, not every hovered card. Verify all foregrounds on the resolved cardSurface and hover color. Keep selected and focused indicators separate as specified in A2.

The revised opaque foregrounds from A1 pass on these card surfaces; their exact additional ratios are given below so this recommendation does not introduce an unverified surface.

| Foreground | Light card #FFFFFF | Dark card: white 2% on #111113 |
|---|---:|---:|
| text (original alpha) | 17.49 | 15.71 |
| textSecondary (original alpha) | 8.52 | 10.46 |
| textTertiary (revised) | 7.00 | 9.64 |
| accentText (revised) | 6.29 | 6.07 |
| attentionText (revised) | 7.09 | 8.43 |
| doneText (revised) | 7.68 | 7.14 |
| dangerText (revised) | 6.47 | 6.55 |

### B3 — minor — “Lucide matches Orbit” is a false equivalence

**Spec L64:** “**Icons:** Lucide at stroke 1.5 (re-exported to match Orbit's 1.5, icons.tsx:1), 16pt in controls, 14pt inline.”

Orbit's `components/icons.tsx` is its own inline SVG set; matching stroke width alone does not match path geometry. Native toolbar and Settings icons also have system norms, identified in the supplied research (`navigation-research.md:22`). A colored Slack app mark in neutral chrome is an additional brand exception that should be deliberate.

**Replace L64 with:**

> Use system symbols for native toolbar and Settings controls, with text labels/tooltips and native sizing. In branded content, reuse Orbit's existing glyph paths where the meaning matches. For missing glyphs, select a coherent 1.5-stroke family and document it as a Pulsar extension, rather than claiming identical Orbit icons. Use 16pt content-control glyphs and 14pt inline glyphs only where legible. Use the Slack service mark only for service identification, not as an unread indicator; unread remains a distinct labeled badge.

### B4 — minor — the provenance overclaims “every value” and “one curve”

**Spec L3:** “Every value below is traced to `design/spec/get-orbit-visual-study.md` (file:line).” **L8:** “`cubic-bezier(0.16, 1, 0.3, 1)` for everything that moves”. **L74:** “500ms reveals, 30ms stagger”.

The 640pt minimum, 420pt trailing detail, 28pt strip, dark-only segment underline and red palette are product decisions, not direct Orbit derivations. Orbit uses different curves for ticks, card hover, nav tilt and continuous motion (`globals.css:135,150,190`; `nav.tsx:239`). Website reveal choreography makes a frequently updated inbox harder to scan and can delay usable content.

**Replace L3, the curve sentence of L8, and L74 with:**

> Orbit supplies the palette family, display voice, restrained borders and deliberate action hierarchy. Every entry is labeled as an exact source value, a native adaptation, or a new Pulsar decision; source file and line are evidence, not blanket certification. Use the expo curve for custom content transitions at 200ms and short overlay transitions up to 250ms. Keep native control and sheet motion native. Remove page-level reveals and per-card staggers from the working inbox; incoming work appears immediately without shifting focus. Actual-hop motion follows B1 and E4; all motion follows A4.

### B5 — major — there is no acceptance bar beyond resemblance

**Spec L5:** “## Principles”. **L82:** “The Home tab (behind a flag), the Needs you tab (merged into Workload), legend chips, the stats line in the header (it moves into the Map's corner count), and per-card drone borders.”

The cuts are mostly good, but they do not establish faster decision-making, predictable keyboard behavior or coherent loading. Linear/Things-level polish is mostly those details. The decorative ring, quiet strip, all-caps status furniture, generic Accept and auto-revealing actions should be cut before spending time on easing. Comparing screenshots alone cannot validate the user's “10x” bar, and the research explicitly has no verified Linear visual study (`navigation-research.md:43,52`).

**Insert after L10 and replace the Out section at L81–82 with:**

> R1 is accepted through task-based comparison with the current build. Using identical seeded session data, a reviewer must identify all waiting requests, open their evidence, perform or hand off the correct next action, recover from failure, and return to the same place using pointer, keyboard and VoiceOver. Measure completion time, missed requests, incorrect actions and recovery success before claiming improvement. Required gates: zero hidden unresolved items; correct shared badge count; no ambiguous action labels; all essential actions reachable without hover; no content or focus jumps on refresh or speech; no webview reload on ordinary area switches; legible first-run/loading/stale/error states; verified contrast in both modes; responsive minimum-width layout and 150% text; and the Map performance budget in E4. Capture light/dark reviews at minimum and normal widths, with Slack, detail, long titles, zero work and many requests. Treat “10x” as the ambition, not an unsupported measured result.
>
> Cut Home and Needs you only after the U1 entry-point migration passes. Cut ambient Map rotation, glow and fabricated loops; the quiet speaking row; generic Accept; working-inbox reveals/staggers; hover-only essential actions; legend chips; duplicate header statistics; and per-card drone borders. Retain a routing list if the Map fails to improve a concrete routing task. Keep Setup directly reachable from Settings and first-run recovery.

## Spec changes to apply

1. **Repair contrast and constrain compositing (A1, A2):** separate brand from text/button colors, replace tertiary text, prohibit layered text fills, and distinguish visible focus from selection. Remove the false blanket AA claim.
2. **Make Workload a lossless decision inbox (U1, U6):** preserve all current request types, including quiet needs; define stable item IDs and one shared count; label actions by effect and preserve unresolved state until actual completion.
3. **Replace the card-detail sheet with responsive nonmodal detail (U2, E2, U3):** define width thresholds, mutually exclusive Slack/detail, a compact vertical Workload layout, responder-scoped commands, and focus restoration.
4. **Cut dishonest and decorative Map motion (B1, E4, A3, A4):** actual-hop-only events, stable accessible nodes, an equivalent list, a stopped idle timeline, bounded rendering and a measured budget.
5. **Specify a dependable native shell and typography path (E1, E3, E5):** real NSToolbar/native segments with overflow, verified licensed TTF/OTF registration, retained per-service web models, process recovery and reversible service theming.
6. **Write task-specific states and speech behavior (U4, U5):** preserve last good data, distinguish zero work from failure, and replace the expanding speaking strip with a user-controllable transcript overlay.
7. **Restore Orbit fidelity without copying website furniture (B2–B4, A5):** use real card surfaces, native control glyphs, deliberate content typography, larger-text reflow, truthful provenance and immediate inbox updates.
8. **Add the R1 acceptance gates and apply the cut list (B5):** compare real tasks against the current build before claiming the requested improvement.

**Verdict: BLOCK.** The three-area direction is viable, but the spec is not ready for implementation sign-off. Resolve the three blocks and the major interaction/platform contracts first. Its present form does not establish the requested improvement over the current build. Apply the replacements and validate the task-based gates before judging the polish achieved.

