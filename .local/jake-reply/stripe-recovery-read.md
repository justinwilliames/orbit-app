# Stripe revenue recovery — read 14 Sep 2026 (Dia, dashboard.stripe.com acct_1PvZMDS8vyxPZfUT)

## Headline: 60.6% -> 61.7% trailing year, but that is NOT evidence about Dunning
| Period | Window | Failed | Recovered | Failure rate | Recovery rate |
|---|---|---|---|---|---|
| 1y | 1 Oct 2025 – 14 Sep 2026 | $331.0K | $204.4K | 13.1% | **61.7%** |
| 6m | 1 Apr – 14 Sep 2026 | $173.7K | $107.0K | 12.4% | **61.6%** |
| 3m | 1 Jul – 14 Sep 2026 | $80,222.75 | $46,420.21 | 12.6% | 57.9% |

Dunning went live 20 Aug. The 1y window is ~11.5 months pre-launch. +1.1pp on a 12-month
average is not attributable to a 3.5-week-old program.

## Monthly — August is truncated, not bad
| Month | In recovery | Recovered | Not recovered | Rate | Status |
|---|---|---|---|---|---|
| Jul 2026 | $1.3K | $23.7K | $11.0K | **66%** | settled (3.6% in flight) |
| Aug 2026 | $10.3K | $18.6K | $4.6K | 55% | **30.7% still in flight** — floor 55.5%, ceiling 86.3% |
| Sep 2026 | $6.4K | $4.1K | $206 | 39% | meaningless, 2 weeks old |

Stripe's own tooltip: "You may see a temporary drop in your recovery rate for the current and
previous month if not all automatic retries have been attempted yet."

**The fair comparator is NOT 60.6%.** July — the last fully settled month, pre-launch — ran 66%,
above its own annual average. August has to clear ~66%, not 60.6%, to be an improvement.

## Config verified live (resolves two open spec items)
- **Smart Retries OFF, Custom retries ON**: 1 / 5 / 9 / 7 / 7 / 9 / 9 / 9 days, 8 attempts.
  Matches technical-spec.md exactly. (Sidebar checklist "Enable smart retries" is Stripe's
  generic "retries configured" tick, not literal Smart Retries — misleading, ignore it.)
- **End-of-schedule action = "cancel the subscription"** — CLOSES the spec's open
  `CONSULT Justin: confirm the end-of-schedule action is set to cancel`. Rung 07 WILL fire.
  Invoice status on exhaustion = "mark the invoice as uncollectible".
- **Stripe recovery emails OFF** for both card and bank-debit failures — Braze owns it, as claimed.
- **Stripe "expiring cards" email is still ON** (hosted Stripe page). Relevant to the queued
  card-expiry program: it would replace this, not create net-new comms.

## Decline mix, 6m (Apr–Sep): $173,194.63 across 609 failures
| Reason | Volume | % vol | Failures | % count |
|---|---|---|---|---|
| Insufficient funds | $106,752.38 | 61.64% | 384 | 63.05% |
| Lost card | $20,975.90 | 12.11% | 67 | 11.00% |
| Do not honor | $11,677.02 | 6.74% | 38 | 6.24% |
| Invalid account | $7,761.40 | 4.48% | 26 | 4.27% |
| Previously declined (do not retry) | $5,280.00 | 3.05% | 16 | 2.63% |
| Other | $20,747.93 | 11.98% | 78 | 12.81% |

62% of failed volume is insufficient funds — the class retries recover on their own as money
lands, which is why a fixed schedule matters more than copy for most of the book. Lost card and
invalid account (16.6% of volume) are the classes that need a human to update a card, and those
are the ones Braze copy can actually move.

## Measurement gap
Stripe's "Recovered volume by method" splits Recovery emails / Retries / Other. Stripe's own
emails are off, so Braze's contribution is invisible to Stripe — it will all land under "Retries"
or "Other". Stripe cannot attribute Braze's work, and there is no holdout (r174 retired them).

## Not yet pulled
Stripe offers "Download a CSV of failed invoices and their recovery status" (Export button).
That is the per-invoice dataset a matched-window cohort comparison needs. Not downloaded —
needs Justin's go-ahead.
