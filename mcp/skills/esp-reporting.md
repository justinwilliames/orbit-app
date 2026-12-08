---
name: esp-reporting
description: >
  Use this skill to pull sent-message numbers out of an ESP and report them with Orbit's
  reporting tools — Braze, Klaviyo, Customer.io, Mailchimp, Iterable or Salesforce
  Marketing Cloud. Trigger on "pull the step numbers from our ESP", "is this step's click
  rate unusual against its own history", "save a period snapshot", "compare the variants
  with an interval and a p value", "channel mix from the ESP", "write the HTML report",
  "which metrics does this ESP's API publish". Do not use it to design a KPI framework,
  an experiment or an executive narrative.
---

# ESP Reporting

Numbers from the ESP, in one shape, with their source. Full method: `docs/LIFECYCLE-REPORTING.md`.

---

## Before you pull

1. Ask which ESP, which program and which period. Ask the time zone. Do not assume.
2. Call `orbit_report_capabilities` for that ESP. Tell the user what is partial, unavailable or unverified before showing a number.
3. No credentials? Take the user's own numbers as `rows`. Leave a metric out when it is missing. Never send 0 for it.

## Pick the tool

| Question | Tool |
|---|---|
| How did each step do? | `orbit_report_step_performance` |
| Is that unusual for this step? | `orbit_report_step_history` |
| Which variant did better? | `orbit_report_variants` |
| Is it moving? | `orbit_report_trend` |
| Keep this period as it stands | `orbit_report_snapshot` |
| Any sending problem? | `orbit_report_deliverability` |
| What share does each channel carry? | `orbit_report_channel_mix` |
| Write it up | `orbit_report_summary`, `orbit_report_html` |

## Rules when you report

- Say the source, the endpoint, when it was pulled, and each rate's denominator.
- "Not available from this API" is not zero. Repeat the words the tool used.
- Opens include machine opens. Lead with clicks or conversions.
- "Outside its usual range" is not a cause. Earlier periods are not a control.
- Say a variant caused something only when the tool returns `causal_reading_allowed: true`. Never set `randomised` unless the user confirmed the split.
- Choose the variant direction before you look.
- "Not enough data" is the answer, not a prompt to lower the minimum.
- When a snapshot comes back as a new version, show what moved.

## Limits

Klaviyo allows two reports a minute. Iterable allows ten metric reads a minute. If a tool returns `rate_limited`, wait the time it names. Pull a history once and save it.

## Finish with

The numbers, what is missing and why, what is unverified, and one thing to check next.
