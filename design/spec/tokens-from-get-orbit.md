# Tokens from get-orbit

Paths are relative to get-orbit; SPEC extensions are identified explicitly.

| Token | Light | Dark | Source |
|---|---|---|---|
| surface | #FFFFFF | #0A0A0B | layout.tsx:200 |
| surfaceAlt | #FAFAFA | #111113 | page.tsx:332 |
| raised | #FFFFFF | #14141A | orbit-demo.tsx:751 |
| fill | black .05 | white .06 | globals.css:265-266 |
| border | black .10 | white .10 | nav.tsx:220 |
| borderStrong | #171717 | white .20 | page.tsx:450 |
| text | black .90 | white .93 | globals.css:248,253 |
| textSecondary | black .70 | white .75 | globals.css:242,246 |
| textTertiary | black .58 | white .45 | Hardening R1 A1 |
| accent | #6366F1 | #818CF8 | globals.css:24,26 |
| accentStrong | #4F46E5 | #6366F1 | globals.css:25 (dark extension) |
| primaryButtonFill | #4F46E5 (white text) | same | Hardening R1 A1 |
| accentTint | accent .08 | accent .10 | page.tsx:247 |
| attention | #B45309 | #F59E0B | globals.css:27,34 |
| done | #047857 | #10B981 | globals.css:35-36 |
| danger | #B91C1C | #F87171 | SPEC extension: Tailwind red-700/400 |
| Selection ring | 2pt solid accent | same | Hardening R1 A2 |
| Keyboard focus | system focus ring | same | Hardening R1 A2 |
| Radius.small / medium / large / xl / pill | 6 / 8 / 12 / 16 / full | same | orbit-demo.tsx:793,676; page.tsx:439,191; activation-key-reveal.tsx:113 |
| Space | 4 / 8 / 12 / 16 / 20 / 24 / 32 | same | page.tsx:332,573 |
| Motion | expo (0.16, 1, 0.3, 1), 200 / 250 / 500ms | same | globals.css:154-238 |
| Typography.display | Bricolage 500, 22pt, tracking -0.44pt | same | layout.tsx:73-78; globals.css:54-57; SPEC native scale |
| Typography.title / body / label / eyebrow | Inter 15/600, 13/400, 12/500, 11/600 | same | layout.tsx:41-46; SPEC native scale |
| Typography.mono | JetBrains Mono 11/500 | same | layout.tsx:48-53; SPEC native scale |

Compatibility aliases: textPrimary → text; raisedSurface → fill; surfaceRaised → raised; warning → attention; success → done. Space.xxs is retained at 4pt. Typography helpers fall back to system fonts when process registration fails. Title tracking is -0.15pt, body line spacing 6.5pt, eyebrow tracking 1.32pt and uppercase via the text style modifier.

Orbit brand asset (original transparent 1024px PNG, copied unchanged):
- `get-orbit/public/images/orbit-icon-white.png` → `Sources/Resources/Brand/orbit-icon-white.png` in both modes.
- Light mode: render as a template tinted `DesignTokens.textPrimary`.
- Dark mode: render the original white mark as-is.

`orbit-icon.png` is a white mark on an opaque black square, not dark ink; it is removed from the bundle. The 112px `orbit-icon-dark.png` is never used or upscaled. `BrandMark`, the Command Centre core and toolbar have transparent backgrounds and no tile, plate, rounded box or clip shape. Glow, orbit ring and pulse surround the mark. The Orchestrator portrait retains its continuous rounded clip.

The area selector and ⌘3 menu read **Command Centre**. The window title follows the selected area. The core has an accessibility label but no visible title; the command layer is only Orchestrator → core, with one centred straight link and an Orchestrator keep-out circle.
