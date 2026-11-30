# get-orbit visual study

Source repo: `~/code/get-orbit` (Next.js, Tailwind v4 via `@tailwindcss/postcss`, `postcss.config.mjs:1-5`, `package.json:43,51`). There is no `tailwind.config`; theme lives in `app/globals.css:5-9`. Paths below are relative to that repo.

## Findings in brief

1. Brand is **one indigo, plus amber and emerald for meaning only** (`globals.css:11-37`). Indigo is for identity and CTAs, not decoration.
2. Dark mode is a near-black `#0A0A0B` page with white-alpha borders, not a grey UI (`layout.tsx:200`, `page.tsx:439`).
3. Motion is quiet: one 60s logo rotation, one 4s float, and a shared ease-out-expo `cubic-bezier(0.16, 1, 0.3, 1)` for nearly everything (`globals.css:159-238`). **Not found:** orbital constellation motion, glows, blur-shadows or brand gradients on the home page.

## Colour tokens

| Token | Light | Dark | Source |
|---|---|---|---|
| brand | `#6366F1` | `#818CF8` (brand-soft) | `globals.css:24,26`; dark use `page.tsx:195`, `globals.css:262` |
| brand-strong (hover) | `#4F46E5` | not defined; no dark variant found | `globals.css:25,229` |
| active (amber) | `#F59E0B` | not defined | `globals.css:27` |
| active-strong (text/badge) | `#B45309` | not defined | `globals.css:34` (contrast note `:28-33`) |
| complete (emerald) | `#10B981` | not defined | `globals.css:35` |
| complete-strong | `#047857` | not defined | `globals.css:36` |
| page background | white | `#0A0A0B` | `layout.tsx:200` |
| alt section background | `neutral-50` (oklch 98.5%, approx `#FAFAFA`) | `#111113` | `page.tsx:332`; `node_modules/tailwindcss/theme.css:250` |
| raised card (demo popover) | white | `#14141a` | `orbit-demo.tsx:751` |
| card fill | white | `white/[0.02]` | `page.tsx:439` |
| border | `neutral-200/60` (oklch 92.2%) | `white/[0.10]` | `page.tsx:439`; `nav.tsx:220` |
| strong border (emphasis) | `neutral-900` | `white/20` | `page.tsx:450` |
| body text | `neutral-600` (oklch 43.9%) | `neutral-400` (oklch 70.8%) | `layout.tsx:200`; `theme.css:256,254` |
| headline text | `neutral-900` (oklch 20.5%) | white | `page.tsx:180`; `theme.css:259` |
| prose body | `rgba(0,0,0,.70)` | `rgba(255,255,255,.75)` | `globals.css:242,246` |
| prose heading | `rgba(0,0,0,.90)` | `rgba(255,255,255,.93)` | `globals.css:248,253` |
| prose faint (captions) | `rgba(0,0,0,.50)` | `rgba(255,255,255,.45)` | `globals.css:271-272` |
| tint chip / code bg | `rgba(0,0,0,.05)` | `rgba(255,255,255,.06)` | `globals.css:265-266` |
| brand-tint icon chip | `brand/[.08]`, hover `.14` | `brand-soft/[.10]`, hover `.16` | `page.tsx:247` |
| focus ring | 2px `#6366F1`, offset 2px, radius 4px | same (no dark variant) | `globals.css:78-82` |
| nav glass | `white/70` + `backdrop-blur-xl` | `#0A0A0B/65` + blur | `nav.tsx:220` |

Dark switching is a class on `<html>` set by an inline script from `prefers-color-scheme` (`layout.tsx:123`, `globals.css:3`).

Pulsar already copies the neutral and indigo rows. See `DesignTokens.swift:5-15`, whose own comment cites Orbit.

## Fonts

| Role | Family | Source | Weights | Licence |
|---|---|---|---|---|
| Body (`--font-sans`) | Inter, variable | vendored `app/fonts/inter-variable.woff2`, `layout.tsx:41-46` | 100-900 | not stated in repo |
| Mono (`--font-mono`) | JetBrains Mono, variable | `app/fonts/jetbrains-mono-variable.woff2`, `layout.tsx:48-53` | 100-800 | not stated in repo |
| Display (`--font-display`) | Bricolage Grotesque, static 500 | `app/fonts/bricolage-500.woff2`, `layout.tsx:73-78` | 500 only | not stated in repo |

- Licence: no licence file or text for the fonts exists in `app/fonts/`, `NOTICE.md` or `package.json`. Font name tables could not be read (no fontTools). **Not verified.** All three are Google Fonts families (`layout.tsx:20-39`). Confirm the licence before bundling in Pulsar.
- The woff2 family name reads "Bricolage Grotesque 96pt ExtraBold Medium" per `fc-scan` (optical-size instance, weight 500).
- Display face applies to every `h1` and `.font-display`, with `letter-spacing: -0.02em` (`globals.css:54-57`).
- Stale comment: `page.tsx:139` says "Fraunces", but the code and `layout.tsx:58` use Bricolage.

## Type scale and weights

| Use | Spec | Source |
|---|---|---|
| Hero h1 | Bricolage 500, `clamp(2.4rem, 6.5vw, 4.5rem)`, tracking -0.02em, leading 1.02 | `page.tsx:180` |
| Inner-page h1 | Inter 800, `clamp(1.8rem, 4.5vw, 2.8rem)`, `tracking-tighter` (-0.05em), leading 1.1 | `how-orbit-is-built/page.tsx:106` |
| h2 | `text-xl sm:text-2xl` (20/24px), 800, `tracking-tight` | `how-orbit-is-built/page.tsx:128` |
| Prose h1/h2/h3 | 2rem/800, 1.5rem/700, 1.15rem/600; tracking -0.025/-0.02/-0.01em | `globals.css:248-250` |
| Hero body | `text-base sm:text-lg`, relaxed leading | `page.tsx:184` |
| Prose body | 1rem, line-height 1.75 | `globals.css:243-244` |
| Eyebrow | 11px, 600, uppercase, tracking 0.18em | `page.tsx:172` |
| Section eyebrow | `text-sm`/`text-xs`, 600-700, uppercase, `tracking-widest` (0.1em), brand colour | `how-orbit-is-built/page.tsx:116,227` |
| Micro labels | 9-10px uppercase `tracking-widest` | `orbit-demo.tsx:752`; `how-orbit-is-built/page.tsx:582` |
| Mono | JetBrains Mono, `text-xs` / 0.85em in code | `activation-key-reveal.tsx:143`; `globals.css:265` |

## Spacing, radius, shadows

- Radius: `rounded-xl` (12px) cards (`page.tsx:439`); `rounded-2xl` (16px) hero panels (`activation-key-reveal.tsx:113`); `rounded-lg` (8px) demo rows (`orbit-demo.tsx:676`); `rounded-md` (6px) inner blocks (`orbit-demo.tsx:793`); `rounded-full` pill CTAs (`page.tsx:191`); prose code 4px, prose images 12px (`globals.css:265,269`). Tailwind values from `theme.css:401-402`.
- Spacing: section padding `py-12 sm:py-20 px-5 sm:px-6` (`page.tsx:332`); card padding `p-4 sm:p-5` (`page.tsx:573`); hero container `max-w-3xl` (`page.tsx:148`); nav height `h-12` inside `max-w-[1080px]` (`nav.tsx:221`).
- Shadows: only Tailwind defaults.
  - Popover: `shadow-2xl shadow-neutral-900/20`, dark `shadow-black/60` (`orbit-demo.tsx:751`). `shadow-2xl` is `0 25px 50px -12px rgb(0 0 0/.25)` (`theme.css:412`).
  - Dropdown: `shadow-xl` (`nav.tsx:435`).
  - Card: `shadow-sm` (`stripo-compose-animation.tsx:148`).
- Glows: none found. Grep for `glow` and coloured shadows returned nothing. Depth comes from borders and alpha fills.
- Card hover: `translateY(-1px)` plus a soft spotlight (`globals.css:213-214`).
- Active ring: `ring-2 ring-[#6366F1]/40`, dark `#818CF8/40` (`how-orbit-is-built/page.tsx:679`).

## Gradients

| Gradient | Source |
|---|---|
| Key-reveal panel: `bg-gradient-to-br from-[#6366F1]/[0.06] to-transparent`, dark `from-[#818CF8]/[0.08]` | `activation-key-reveal.tsx:113` |
| Stripo card: `from-neutral-50 to-white`, dark `from-neutral-950 to-neutral-900` | `stripo-compose-animation.tsx:148` |
| Card spotlight: `radial-gradient(400px circle at var(--mx,50%) var(--my,50%), rgba(0,0,0,.03), transparent 40%)`, dark `rgba(255,255,255,.04)` | `globals.css:197-211` |

No gradient is used on the hero, buttons or logo (`globals.css:224-230`: flat `#6366F1`).

## Keyframes and motion

| Name | Duration / easing | What | Source |
|---|---|---|---|
| `pageFadeIn` | 300ms `ease-out` | opacity .3 to 1 on route change | `globals.css:106-112` |
| `orbitFloat` | 4s `ease-in-out` infinite | translateY 0, -6px, 0 (hero logo) | `globals.css:115-121` |
| `orbitRotateSlow` | 60s `linear` infinite | 360deg logo rotation (defined; the nav logo uses a hover tilt instead) | `globals.css:130-136`; `nav.tsx:235-247` |
| `tickIn` | 280ms `cubic-bezier(0.68, -0.55, 0.27, 1.55)` | scale .6, 1.15, 1 overshoot | `globals.css:144-151` |
| `modalIn` | 0.25s `cubic-bezier(0.16, 1, 0.3, 1)` | fade + translateY 12px + scale .97 | `globals.css:154-160` |
| `copyPulse` | 0.3s `cubic-bezier(0.16, 1, 0.3, 1)` | scale 1, 1.08, 1 | `globals.css:233-238` |
| `fadeIn` (inline, global) | 180ms `ease-out`, 30ms stagger per item | opacity + translateY 2px | `stripo-compose-animation.tsx:253-254,278-283` |

Transitions, not keyframes:

- Scroll reveal: 0.7s `cubic-bezier(0.16, 1, 0.3, 1)`, translateY 20px (`globals.css:163-168`).
- Stagger: 0.5s, same curve, translateY 12px (`globals.css:175-180`).
- Buttons: 0.2s, same curve; hover `translateY(-1px)`, press `scale(.97)` (`globals.css:217-230`).
- Card: 0.2s `ease` (`globals.css:190`).
- Logo tilt: hover `rotate(18deg)`, 500ms on hero (`page.tsx:161`), 300ms `ease-out` in nav (`nav.tsx:235`).
- Demo steps: `duration-500` fade + translateY 3 (12px) (`orbit-demo.tsx:490`); `duration-300` rows (`orbit-demo.tsx:676`); height reveal `grid-rows 0fr to 1fr`, `duration-[900ms] ease-out` (`orbit-demo.tsx:426`); typing dots use `animate-bounce` with 0/150/300ms delays (`orbit-demo.tsx:402-404`).
- Reduced motion: durations forced to 0.01ms, reveals shown, floats off (`globals.css:85-98`).
- Motion vocabulary: reveal-up, stagger, ambient float, slow rotation, hover lift. There is no orbital path, particle or constellation motion in the files read. For a Map view this means Pulsar would be extending the brand, not copying it.

## Iconography and logo

- Icon set: custom inline SVG in `components/icons.tsx` (`Icons.compass`, `.mail`, etc.), 20x20 box, 24 viewBox, **stroke 1.5**, round caps and joins, `currentColor` (`icons.tsx:1`). No lucide, heroicons or react-icons dependency (`package.json` grep returned nothing).
- Small UI arrows and ticks use stroke 2.5 (`page.tsx:268,635`).
- Icon tile: 48px, `rounded-xl`, brand at 8% tint, 24px glyph that scales 1.1 on hover (`page.tsx:247`).
- Logo: PNG mark `public/images/orbit-icon-dark.png` (light mode) and `orbit-icon-white.png` (dark mode), swapped by `dark:hidden` / `hidden dark:block` (`nav.tsx:235-247`). Sizes: 22px in nav, 56px in hero (`page.tsx:157-171`). Wordmark is plain text "Orbit" beside the mark (`nav.tsx:251`). The mark is monochrome, not indigo. Favicon `public/images/orbit-icon.png` (`layout.tsx:154`). A Pulsar icon exists at `public/images/pulsar-icon.png`.

## Tone

Plain, first-person, evidence-led, no hype. Examples:

- "A lifecycle marketer, built into Claude." (`page.tsx:181`)
- "the first thing it ever caught was its own brand colour, too faint to read" (`page.tsx:185`)
- "The cadence is real, not a launch calendar." (`how-orbit-is-built/page.tsx:198`)
- Contrast reasoning is stated in code comments (`globals.css:28-33`).

For Pulsar UI: short declarative labels, numbers over adjectives, no exclamation marks.

## Proposed Swift token mapping

Existing `DesignTokens.swift` names are kept. New rows are marked **new**.

| Token | Light / dark | Source |
|---|---|---|
| `accent` (exists) | `#6366F1` / `#818CF8` | `globals.css:24,26` |
| `accentStrong` (new) | `#4F46E5` / use `#6366F1` (no dark source) | `globals.css:25` |
| `warning` (exists) | `#B45309` / `#F59E0B` | `globals.css:27,34` |
| `success` (exists) | `#047857` / `#10B981` | `globals.css:35-36` |
| `surface` (exists) | `#FFFFFF` / `#0A0A0B` | `layout.tsx:200` |
| `surfaceAlt` (new) | `#FAFAFA` (neutral-50 oklch 98.5%) / `#111113` | `page.tsx:332`; `theme.css:250` |
| `surfaceRaised` (new) | `#FFFFFF` / `#14141A` | `orbit-demo.tsx:751` |
| `raisedSurface` (exists) | `black .05` / `white .06` | `globals.css:265-266` |
| `border` (exists) | `black .10` / `white .10` | `globals.css:277-278` |
| `textPrimary` (exists) | `black .90` / `white .93` | `globals.css:248,253` |
| `textSecondary` (exists) | `black .70` / `white .75` | `globals.css:242,246` |
| `textTertiary` (exists) | `black .50` / `white .45` | `globals.css:271-272` |
| `focusRing` (new) | 2px `#6366F1`, offset 2 | `globals.css:78-82` |
| `Radius.pill` (new) | full capsule | `page.tsx:191` |
| `Radius.large/xl` | 12 / 16 (add 16) | `theme.css:401-402` |
| `Font.display` (new) | Bricolage Grotesque 500, tracking -0.02em (bundle; licence not verified) | `layout.tsx:73-78`; `globals.css:54-57` |
| `Font.body` / `mono` (new) | Inter / JetBrains Mono (Inter is not system-installed; bundle or fall back to SF) | `layout.tsx:41-53` |
| `Eyebrow` (new) | 11pt, 600, uppercase, tracking 0.18em | `page.tsx:172` |
| `Motion.easeOutExpo` (new) | `cubic-bezier(0.16, 1, 0.3, 1)` = `.timingCurve(0.16, 1, 0.3, 1)` | `globals.css:159,166,218,238` |
| `Motion.fast / base / reveal` (new) | 0.2s / 0.25-0.3s / 0.5-0.7s | `globals.css:218,159,166,178` |
| `Motion.pop` (new) | 280ms `cubic-bezier(0.68,-0.55,0.27,1.55)` | `globals.css:150` |
| `Motion.float` (new) | 4s ease-in-out, 6pt amplitude | `globals.css:115-121` |
| `Motion.rotateSlow` (new) | 60s linear | `globals.css:134-136` |
| `Motion.lift` (new) | translateY -1pt hover, scale .97 press | `globals.css:220-221` |
| `Motion.reduced` (new) | honour Reduce Motion: no float, rotate or reveal | `globals.css:85-98` |
| `Icon.stroke` (new) | 1.5pt round (UI marks 2.5) | `icons.tsx:1`; `page.tsx:268` |
| `Logo.mark` (new) | dark mark on light, white mark on dark | `nav.tsx:235-247` |

## Not verified

- Font licences, and the exact font family tables.
- Any page beyond those listed (the repo has many).
- Rendered appearance: all values are from source, not screenshots.
