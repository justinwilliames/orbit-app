# The work log (Missions)

Missions shows one file and nothing else: `~/.claude/pulsar/work-log.json`. The
Orchestrator curates it; Pulsar only reads it. The writing rules ship in
[`ORCHESTRATOR.md`](../ORCHESTRATOR.md) §5 (what to write, with an example writer)
and §7 (the recurring check-in). Setup installs both, and the workspace skill
tells a new Orchestrator to start the check-in.

```json
{
  "version": 1,
  "curatedAt": "2026-01-05T09:30:00+10:00",
  "rows": [
    {
      "id": "palette",
      "title": "Sample palette",
      "state": "needs_you",
      "line": "Two options are ready.",
      "needs": "Choose ocean or forest.",
      "updatedAt": "2026-01-05T09:20:00+10:00",
      "link": "https://example.com/palette"
    }
  ]
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `version` | yes | `1`. Readers also accept the same value under `schema`. |
| `curatedAt` | yes | ISO 8601 with a time zone. |
| `rows` | yes | An array; `[]` means nothing is in progress. |
| `id`, `title` | yes, per row | Non-empty strings; ids are unique. |
| `state` | yes, per row | `needs_you`, `working`, `waiting`, `done`. |
| `line`, `updatedAt`, `needs`, `link` | no | `needs` shows only on `needs_you` rows. |

Other keys are ignored, so a writer may add its own (for example `curatedBy`).

How Pulsar reads it:

- Groups: Needs you, Working, Waiting on others, Done today. A `done` row hides
  24 hours after its `updatedAt`.
- Clicking a row opens its `link` (`http` or `https` only), otherwise it puts
  "About <title>: " in the Orchestrator's message box without sending.
- More than 45 minutes after `curatedAt` the header says "Not updated since …".
- A missing file shows an empty state. A partial, invalid, oversized (over 1 MB) or
  unknown-version file shows a message and keeps the last good list.
- A row that breaks the rules is left out and counted; the other rows still show.
- File-system events trigger reads, including atomic renames and a folder that
  appears later. There is no polling.
