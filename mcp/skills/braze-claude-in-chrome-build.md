---
name: braze-claude-in-chrome-build
description: "Operating manual for driving the Braze dashboard via Claude in Chrome — canvas flow editing, audience-path group edits/deletes, save semantics, validation checks, page-load quirks, and the API-vs-dashboard data split. Trigger on: 'edit the canvas in the browser', 'braze claude in chrome', 'drive braze', 'delete/change an audience group', 'fix the canvas in the dashboard', 'save the canvas', 'check braze validation', 'archive a segment', 'archive a campaign', 'rename a segment', 'rename a canvas', 'rename the steps', 'underscores not spaces', 'is this segment in use', or any Braze dashboard mutation (the public API is read-only for canvas config, and has no delete/archive/rename for segments or campaigns). Pairs with braze-canvas-qa (the WHAT-to-check checklist); this skill is the HOW-to-drive manual. Covers editing an existing canvas AND building a new one from scratch — the 6-step creation wizard (incl. conversion events, exit criteria, and live event-name verification), driving React widgets via javascript_exec when screenshots wedge, the three-rung escalation ladder (JS/fiber -> Claude-in-Chrome clicking -> OS-level Codex Computer Use), the proven one-change-Save-verify canvas-surgery loop, and the four things the REST API is structurally blind to (entry audience, audience-path filters, delay durations, template-vs-inline bodies)."
---

# Braze via Claude in Chrome

Drive the Braze dashboard in the browser for work the API cannot do. Read through the
API first, change one thing at a time, and verify every change after saving.

## 1. What goes where

| Need | Route |
|---|---|
| List or read canvases, campaigns and segments | API or `orbit_read_braze_canvas` |
| Create or edit canvas structure | Dashboard |
| Audience path filters, delays, quiet hours, conversion events | Dashboard |
| Email template create or update | API (`orbit_sync_to_braze`) |
| Launch, resume or stop | The user, in the dashboard |

Segments and canvases read through the API do not carry every dashboard setting.
Delay durations, filters and preheader whitespace need eyes on the page.

## 2. Connect

Use the user's existing Braze session. Never enter credentials. Open the object from
search rather than building its URL by hand, and keep only one editing tab per canvas:
a second tab can make the first one's save fail.

## 3. Click path

Work by screenshot, then click, then type, then screenshot again. Use scripts to read
page state. If a scripted action fails twice, switch to manual clicking. Report a step
as blocked only after the manual route has failed, with a screenshot.

## 4. Edit loop

1. Read the current state.
2. Make one change and close its panel.
3. Save.
4. Read the object back and compare the changed field and its last-updated time.
5. Continue only when the readback matches.

On an active canvas, Save stores a draft. The live canvas changes only when the draft
is published, which is the user's decision. If Braze reports that somebody else
changed the canvas, cancel, reload and redo the edit against the fresh version.

## 5. Structure

- Check whether Audience Paths can come first in the chosen canvas; if not, add a step.
- Configure every audience group before connecting its branch.
- Include a fallback branch and confirm where it leads.
- Give every step a name, using the workspace convention. See `braze-namer`.
- Read delays from the step's settings, not from its name.

## 6. Filters

Choose the comparison from the control's own list. Never infer an internal code. For a
boolean attribute, "is false" and "false or not set" select different people, so
confirm which one the program needs and check the reachable audience.

## 7. Templates

In a message step, open the editor, choose the template and confirm the subject,
preheader and body in the preview. Template search may rank loosely, so compare the
full name before choosing. If the picker fails, reload once before trying another
route. Check the preheader whitespace setting by eye.

## 8. Archive and rename

Before archiving a segment, campaign or canvas, find what references it and show the
user. Archive one object, confirm the result, then continue with the rest. Rename the
same way. Analytics-friendly names use underscores rather than spaces.

## 9. Preview

Preview with a chosen test user and with an empty profile. Confirm every Liquid
fallback. A local render does not replace the Braze preview.

## 10. When the page misbehaves

A hidden tab can stop responding, so bring it to the front. If screenshots fail, open a
fresh tab. Save often, and never assume an unsaved edit survived a reload.

## Related protocols

`braze-canvas-qa` · `braze-canvas-creator` · `braze-operator` · `braze-mcp-operations` ·
`braze-namer`
