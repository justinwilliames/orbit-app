# Lifecycle reporting

The `orbit_report_*` tools turn any supported ESP's numbers into one shape, then report on them. They only read. Nothing leaves the machine except the read calls to the ESP the user configured.

## Rules

1. A number the API does not publish is `not_available`, shown as "not available from this API". A documented field missing from a particular response is `missing_in_response`. Neither is ever zero. A zero is a zero only when the ESP returned one.
2. A total is withheld when any part of it is missing. Adding up the parts that happened to arrive understates the truth.
3. Every output carries source, endpoints, pulled-at, definitions and denominators.
4. Comparison is not cause. Causal wording needs a control arm and a confirmed random split; otherwise outputs say "difference".
5. Behaviour not confirmed in public docs is marked `verified: false`.

## Metric model

Dimensions: platform, program, step, variant, channel, period (start and end inclusive, basis, time zone), currency.

| Metric | Meaning |
|---|---|
| `send` | Messages the ESP says it sent |
| `delivered` | Accepted by the receiving system |
| `bounce` | Not accepted, hard and soft together |
| `unique_open` | Opens counted once per person or message. Not human reading: mail clients and proxies open automatically |
| `unique_click` | Clicks counted once per person or message |
| `unsubscribe`, `complaint` | As attributed by the ESP |
| `conversion` | The ESP's own conversion event, in the ESP's attribution window |
| `revenue` | As attributed by the ESP, in `currency` |
| `entries` | Journey entries. A denominator only |

Each cell is `{ value, status, field, verified, note }`. Status is `ok`, `derived`, `not_available`, `missing_in_response` or `incomplete`.

| Rate | Numerator / denominator |
|---|---|
| `delivery_rate`, `bounce_rate` | delivered, bounce / send |
| `open_rate`, `click_rate`, `unsubscribe_rate`, `complaint_rate` | metric / delivered |
| `click_to_open_rate` | unique_click / unique_open |
| `conversion_rate` | conversion / delivered |

Where `delivered` is not available for every row compared, the denominator falls back to `send`, then `entries`, for all of them together, and the output names it. Rates from different denominators are never compared. A zero denominator gives no rate.

Period basis: `event_window` (events dated inside the period), or `lifetime` (totals since send, selected by send date). Lifetime numbers cannot make a trend for one step; a saved snapshot per period can.

Summed daily unique counts can count one person more than once across days. Rows built that way say so.

## Statistics

### Step against its own history

The question is whether this period is unusual for this step. The method is a quasi-binomial prediction interval.

- Rate `p` is pooled over the earlier periods: total events over total denominator.
- A plain two-proportion test assumes the rate never moves between periods except by sampling. Real steps drift with audience and season, so at volume that test flags nearly everything. The between-period spread is therefore measured: `phi = max(1, Pearson X² / (k - 1))`.
- The standard error for a new period of size `n` against history of size `N` is `sqrt(phi · p(1-p) · (1/n + 1/N))`, referred to Student's t with `k - 1` degrees of freedom, because `phi` is estimated from only `k` periods. Flooring `phi` at 1 stops a lucky calm run from narrowing the range.
- The interval is 95%. P values are two-sided and Benjamini–Hochberg adjusted over every step and metric tested in that call. A step is flagged only at an adjusted value of 0.05 or less.
- Minimum sample: 5 earlier periods, a denominator of 100 in every period, and at least 5 expected events and non-events in the current and in each history period. Five periods leave 4 degrees of freedom; below that the t multiplier is so wide the range says nothing. Below any minimum the answer is "not enough data", with the shortfall named.

Alternatives not used: a z-score of period rates (ignores that periods differ in size), and a control chart with fixed limits (needs a longer stable baseline than most programs have).

It describes; it does not say why. Earlier periods are not a control.

### Variants

Counts and rate per arm; difference against a named baseline with a 95% Newcombe interval from Wilson limits, which holds up at small counts and rates near zero; a one-sided p in a direction stated before looking. The p is a pooled two-proportion z when every expected cell is 5 or more, else Fisher's exact test. Holm adjustment covers more than two arms. One-sided p answers "is it better in the named direction" and nothing else. Minimum 100 per arm. A metric that can exceed its denominator (total orders) is not tested. The test assumes independent units: message counts with repeat recipients overstate certainty.

Causal wording appears only when `control_variant_id` names an arm and `randomised: true` is given.

### Trend

Mann–Kendall with tie correction and continuity correction, plus the Theil–Sen slope. Both use ranks or medians, so one odd period does not create a trend. At least 8 periods. Serial correlation makes the p optimistic, and the output says so.

### Deliverability watch

Rates with Wilson 95% intervals. `breach`: the lower limit is over the threshold. `watch`: the point is over. Minimum 1,000. Complaint thresholds of 0.1% and 0.3% follow Google's sender guidelines, which define them on Gmail's own spam rate; an ESP complaint rate is not the same measure and Gmail does not report complaints to ESPs. The 2% bounce and 0.5% unsubscribe defaults are editable house defaults, not published limits.

## Snapshots

A snapshot is the pulled rows for one program and period, written once under `reports/snapshots` in the output folder, with a SHA-256 of its content. Files are created exclusively and made read-only. Saving identical numbers returns the existing version. Different numbers are a restatement: version 2 is written beside version 1 and records the cells that changed. Reading checks the hash.

## Tools

| Tool | Does |
|---|---|
| `orbit_report_capabilities` | The matrix below, per metric, no network |
| `orbit_report_step_performance` | Counts and rates by step |
| `orbit_report_step_history` | Steps against their own earlier periods |
| `orbit_report_variants` | Variant comparison |
| `orbit_report_trend` | One metric over periods |
| `orbit_report_snapshot` | Save, get, list |
| `orbit_report_deliverability` | Delivery rates against thresholds |
| `orbit_report_channel_mix` | Share by channel |
| `orbit_report_summary` | Markdown plus JSON |
| `orbit_report_html` | Self-contained local HTML file |

All of them take a live source (`platform`, `program_id`, `start`, `end`), a `snapshot_id`, or `rows` from anywhere else.

## Limits

Reads page to the end or to a stated cap, and an output built on a capped read says `truncated`. A 429 with a short Retry-After is retried; a longer one is returned as `rate_limited` with the wait. No retry loops past that. Klaviyo's reporting endpoints allow 1 a second, 2 a minute and 225 a day; Iterable's metrics endpoint allows 10 a minute; Customer.io's App API allows 10 a second.

## ESP matrix

Checked 2 December 2026 against public documentation. "Doc" means every mapped field and parameter was read there.

| ESP | Overall | Doc-verified | Read | Gaps |
|---|---|---|---|---|
| Braze campaign | Full | Yes | `GET /campaigns/data_series` (1–100 days) | Email has every metric. Conversion and revenue are campaign level, not per variation. Revenue is USD. Day time zone not documented |
| Braze Canvas | Partial | Partly | `GET /canvas/data_series` (1–14 days, chunked) | Step email documents sent and unique_opens, and says more may come. Delivered, unique clicks, bounces, unsubscribes and spam are read when present, unverified. Variants have entries, conversions and revenue only |
| Klaviyo flow | Full | Yes | `POST /api/flow-values-reports`, `POST /api/flow-series-reports` (daily, 60 days a call) | Conversion metric id required. Account time zone always applies. Account currency |
| Klaviyo campaign | Full | Yes | `POST /api/campaign-values-reports` | As above. One-off, so no history for one step |
| Customer.io campaign | Partial | Yes | `GET /v1/campaigns/{id}/actions`, `.../actions/{id}/metrics?version=2` | No revenue. No variant marker |
| Customer.io newsletter | Partial | Partly | `GET /v1/newsletters/{id}/contents`, `.../contents/{id}/metrics` | No revenue. Version 1 only: last 45 days, Eastern time; alignment unverified |
| Mailchimp campaign | Partial | Yes | `GET /reports`, `GET /reports/{id}` | Lifetime only. Delivered is derived. A/B arms have no send count. Orders, not unique converters. Customer Journeys not reported |
| Iterable campaign, workflow | Partial | No | `GET /api/campaigns`, `GET /api/campaigns/metrics` (CSV) | Endpoint documented; CSV headers are not. A header that is not recognised is missing, never guessed |
| Iterable experiment | Partial | No | `GET /api/experiments/{id}/totals` | Shape documented, metric keys not. Lifetime only |
| Salesforce Marketing Cloud journey | Partial | No | `GET /interaction/v1/interactions?extras=stats` | Entries and goal count only, lifetime, unverified: the reference returned 403. Email send, open and click totals are not in this REST read |

## Sources

Braze OpenAPI files for the two endpoints; Klaviyo OpenAPI `stable` (2026-10-15) and reporting overview; Customer.io App API OpenAPI; Mailchimp Marketing API 3.0 schema; Iterable OpenAPI. Statistics: McCullagh and Nelder on quasi-likelihood; Newcombe 1998; Benjamini and Hochberg 1995; Holm 1979; Mann 1945; Sen 1968; Wilson 1927.
