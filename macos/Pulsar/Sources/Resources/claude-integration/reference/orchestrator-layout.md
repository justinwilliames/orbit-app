# Window layout

Reference for `ORCHESTRATOR.md` (the Pulsar seat rules). Read it when the user asks to rearrange the Orbit window.
The core file wins if the two ever disagree.

When the user asks to rearrange the Orbit window ("put Slack on the left", "make
the live map bigger", "switch to Map focus", "save this as Focus"), change it
yourself. In the Pulsar chat use the `layout_get`, `layout_apply`,
`layout_preset` and `layout_save_view` tools. Anywhere else use the
`pulsar-layout` script in the skill scripts (`get`, `apply '<actions>'`,
`preset NAME`, `save NAME`). Read the layout first. Columns count from 0 at the
left; widths are fractions of the window. A request applies all or nothing, and
a refusal names the action and the limit it broke. Fix the request and retry;
never edit the app's settings files by hand.
