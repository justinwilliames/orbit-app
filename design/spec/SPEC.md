# Pulsar design spec v1 (get-orbit family)

Source of truth: ~/code/get-orbit. Every value below is traced to `design/spec/get-orbit-visual-study.md` (file:line). Where Orbit has no precedent (the live Command Centre), Pulsar extends it using Orbit's own curve and palette, and says so.

## Principles
1. **One accent, meaning-only colour.** Indigo marks identity, selection and primary action. Amber is for waiting or attention, emerald for done or healthy, red for blocked. Nothing is decorative.
2. **Depth from borders and alpha, not shadows.** Dark mode is near-black with white-alpha borders. Shadows only on floating layers (popover, sheet).
3. **Quiet motion, one curve.** `cubic-bezier(0.16, 1, 0.3, 1)` for everything that moves, 200ms for controls, 250ms for sheets. Ambient motion only on the Command Centre. Reduce Motion turns all of it off.
4. **Fewer, better surfaces.** Three areas: Orchestrator, Workload, Command Centre. Settings is a sheet. Slack is a toggleable side panel. Home and Needs you are gone.
5. **Labels over icons; numbers over adjectives.** Short declarative copy, no exclamation marks.

## Tokens (Swift: `DesignTokens`)
| Token | Light | Dark | Source |
|---|---|---|---|
| surface | #FFFFFF | #0A0A0B | layout.tsx:200 |
| surfaceAlt (sections, canvas) | #FAFAFA | #111113 | page.tsx:332 |
| raised (popover, sheet) | #FFFFFF | #14141A | orbit-demo.tsx:751 |
| fill (cards, chips) | black 5% | white 6% | globals.css:265-266 |
| border | black 10% | white 10% | nav.tsx:220 |
| borderStrong | neutral-900 | white 20% | page.tsx:450 |
| text | black 90% | white 93% | globals.css:248,253 |
| textSecondary | black 70% | white 75% | globals.css:242,246 |
| textTertiary | black 50% | white 45% | globals.css:271-272 |
| accent | #6366F1 | #818CF8 | globals.css:24,26 |
| accentStrong | #4F46E5 | #6366F1 | globals.css:25 |
| accentTint | accent 8% | accent 10% | page.tsx:247 |
| attention | #B45309 | #F59E0B | globals.css:27,34 |
| done | #047857 | #10B981 | globals.css:35-36 |
| danger | #B91C1C | #F87171 | Tailwind red-700/400 (not in Orbit; AA checked) |
| focusRing | 2px accent, 2px offset | same | globals.css:78-82 |

Radius: 6 (inner), 8 (rows, controls), 12 (cards), 16 (panels, sheets), full (pills). Source: page.tsx:439, activation-key-reveal.tsx:113, orbit-demo.tsx:676,793.
Spacing (4pt grid): 4, 8, 12, 16, 20, 24, 32. Card padding 16; section padding 24. Source: page.tsx:332,573.
Shadow: popover/sheet only, `0 25px 50px -12px` at black 25% light, 60% dark (orbit-demo.tsx:751).

## Type
Fonts are Inter (UI), Bricolage Grotesque 500 (display: screen titles) and JetBrains Mono (ids, counts in tables). All three are Google Fonts families under the SIL OFL 1.1. Bundle them with the licence in THIRD-PARTY-NOTICES. Until a licence file is verified from the upstream repo, fall back to the system font and log it.
| Style | Font | Size/weight | Tracking |
|---|---|---|---|
| display | Bricolage 500 | 22 | -0.02em |
| title | Inter | 15 / 600 | -0.01em |
| body | Inter | 13 / 400, line 1.5 | 0 |
| label | Inter | 12 / 500 | 0 |
| eyebrow | Inter | 11 / 600 uppercase | 0.12em |
| mono | JetBrains Mono | 11 / 500 | 0 |

## Layout grid
Window minimum 640pt. Content inset 20pt. The Slack panel is a right column (default 50/50, at least 320pt each). Cards flow on an 8pt rhythm. The Command Centre canvas fills the content area.

## Navigation (from navigation-research.md, option A)
- A unified toolbar with the window's own title area. Leading: the Pulsar mark (22pt, monochrome, like Orbit's nav logo). Centre: a segmented control with text labels, **Orchestrator · Workload · Command Centre**, and the Waiting on you count as a badge on Workload. Trailing group: Voice, Slack (Slack's own app icon plus an unread badge), Settings (gear opens a sheet).
- Cmd-1/2/3 switch areas; Cmd-\ toggles Slack; Cmd-, opens Settings; Cmd-R reloads the visible web panel.
- The window title is the current area name. The Command Centre tab and window title both use **Command Centre**; the core has no visible text label.
- The speaking strip lives under the toolbar as a 28pt line, slim when quiet. When a drone speaks it expands to its portrait, name and role, and the line.

## Components
- **SegmentedNav:** 28pt tall, radius 8, fill track; selected segment raised (surface plus border plus a 1px accent underline in dark). 200ms curve.
- **Button:** primary (accent fill, white text, radius 8, press scale 0.97); secondary (fill plus border); ghost (text only). 28pt tall; label style.
- **Chip/Badge:** pill, fill plus textSecondary; status chips use a dot of the meaning colour, never a coloured fill.
- **Card:** radius 12, fill, border; hover lift of 1px plus border to borderStrong (globals.css:213-214); selected shows a 2px accent ring at 40% (how-orbit-is-built/page.tsx:679).
- **Sheet (card detail):** raised, radius 16, shadow, 420pt wide from the trailing edge. Esc or click outside closes it. Arrow keys move between cards.
- **Empty state:** one line of text in textSecondary plus one action. No illustrations.
- **Loading state:** a skeleton of the real layout (fill blocks), not a spinner. Error: one line plus Retry.
- **Icons:** Lucide at stroke 1.5 (re-exported to match Orbit's 1.5, icons.tsx:1), 16pt in controls, 14pt inline.

## Screens
- **Orchestrator:** the claude.ai panel fills the content area; skinned to the tokens (fonts, surface, border). It stays mounted across area switches.
- **Workload:** the kanban columns are Waiting on you · Moving · Stalled · Idle, then folded Done / Gone quiet / Tucked away. Column header: eyebrow plus count. Card: section eyebrow, title (title style), one-line "now" summary, and actions (Chat, Accept) as secondary buttons that appear on hover or focus and are always visible on Waiting on you. Click opens the detail sheet.
- **Command Centre:** a live constellation (extends Orbit, see Motion). Only readable real sessions: running now, or their own transcript / lastActivityAt in the last 10 minutes. Hops alone never activate cards; all scheduled routine runs are excluded.
- **Settings:** a sheet with grouped sections (Voice, Panels, Setup, About), on the macOS Form style with tokens.
- **Slack panel:** a header strip using the same toolbar language; the Channels toggle is a secondary button; the skin maps Slack's top bar to surface tokens; the one-pane overlay keeps Slack's own theme colour.

## Motion
- Curve `ease-out-expo` = cubic-bezier(0.16, 1, 0.3, 1). Durations: 200ms controls, 250ms sheets, 500ms reveals, 30ms stagger (globals.css:154-238, stripo-compose-animation.tsx:253).
- **Command Centre (extension):** the Command Centre is the core at the centre, with a slow 60s rotation of its ring (Orbit's `orbitRotateSlow`, globals.css:130-136) and a soft radial glow in accent at 12–20%. Active sessions sit on one or two orbits as small cards (section colour dot, title, status_detail). Packets are 4pt accent dots travelling along curved (quadratic) paths: outbound core→session, return session→core, in staggered loops, with more packets for sessions with more recent hops. A real hop draws a brighter packet plus a 400ms pulse on the receiving node. Nodes fade in and out over 500ms. The renderer is a single `TimelineView(.animation)` plus `Canvas`, paused when the tab isn't visible or the window is hidden, and static under Reduce Motion.
- No other ambient animation in the app.

## Accessibility
Text contrast AA (4.5:1) in both modes, computed. Focus ring on every control. Every icon-only control has a label and a tooltip. Reduce Motion is honoured.

## Out (cut)
The Home tab (behind a flag), the Needs you tab (merged into Workload), legend chips, the stats line in the header (it moves into the Command Centre's corner count), and per-card drone borders.

## Hardening R1 resolutions (see HARDENING-R1.md)
- **A1 contrast (adopted):** textTertiary light becomes black 58% (it was 50%, which failed). Primary buttons fill with #4F46E5 in both modes and white text (about 6.3:1). The accent (#6366F1/#818CF8) stays for marks, rings and selected states, never as a fill behind small text. Semantic colours (attention, done, danger) are dots or icons, never text on tinted fills.
- **A2 (adopted):** selection is a 2px solid accent ring (at least 3:1). Keyboard focus uses the system focus ring, distinct from selection.
- **U1 (adopted):** Workload is lossless. Every request type Needs you showed appears in Waiting on you, or in "Gone quiet" if older than 3 days. One shared function feeds every count.
- **U2/E2 (adopted):** card detail is a nonmodal inspector. Below 1100pt window width it replaces the Slack column while open, and Slack returns when it closes.
- **E3 (adopted):** register the fonts at launch and verify each family name resolves. If WOFF2 registration fails, fall back to the system font and log it; no silent substitution.
- **B1 (overruled, reason):** the owner explicitly asked for a constant, illustrative stream. It stays, honestly weighted: the packet count comes from real hops in the last 10 minutes, real hops are brighter, a subtle ambient core motion (slow orbit, gentle pulse) always runs while the Command Centre is visible, with packets layered on top only from real activity; the timeline pauses only when the tab is hidden or under Reduce Motion; and an accessible list of active sessions sits beside it.
- **U5 (overruled):** the owner asked for the speaking strip. It stays slim (28pt) and expands in place without shifting content (an overlay, not a reflow).

The command layer is Orchestrator → core only: no You node. The portrait is centred horizontally with one straight link down and its own keep-out circle. Core and toolbar use the transparent 1024px white Orbit mark in both modes (template-tinted textPrimary in light mode), without a plate or clip. The Orchestrator portrait keeps its rounded clip.
