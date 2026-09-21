# Is the 60.6% failed-payment recovery number moving?

Voyager · 14 Sep 2026 · PostHog project 103224 warehouse (`stripe.charge`, `stripe.invoice`, `__interface_billing_events_recent`)

## The one-line answer

**Cannot be called yet — and the honest matched read says "no measurable change".** At a matched 14-day window the post-launch cohort recovered **A$6,891 of A$13,370 (51.5%, 52 episodes, first failure 20–31 Aug)** against a pre-launch Feb–Jul cohort truncated to the same 14 days at **A$98,380 of A$198,980 (49.4%, 634 episodes)**. A 2.1-point gap on 52 episodes is noise. The 60.6% bar is neither beaten nor missed, because **no post-launch episode has reached day 56** — the oldest is 21 days old.

## What 60.6% actually measures — reproduced [instrumented]

The lifecycle brain **does not define it anywhere** — PRD risk R7 ("Stripe silent-retry baseline unknown") is still logged `NEED IT`; Phase 0 never ran. It exists only in Justin's 23 Aug Slack post: *"Stripe recovered 60.6% of failed payment value on its own, $188.9K of $311.4K."* I re-derived it from Stripe's invoice and charge records.

| Element | Reproduced definition | Value |
|---|---|---|
| Grain / universe | One `livemode` AUD Stripe invoice with ≥1 failed charge; **first failed charge** 23 Aug 2025 – 22 Aug 2026 | n = **993** |
| Basis | **Value-weighted** `amount_due`, AUD cents — not episode count | — |
| Denominator | Failed value | **A$312,369** (Justin: $311.4K, −0.3%) |
| Numerator | Same invoices paid, **as at 23 Aug 2026** | **A$187,508** (Justin: $188.9K, −0.7%) |
| Rate | 187,508 / 312,369, trailing year to 22 Aug 2026 | **60.0%** (Justin: 60.6%) |

Reproduction agrees. **One consequence nobody has priced: the bar is not fixed.** That same 993-invoice cohort re-read today is **A$194,487 / A$312,369 = 62.3%** — up 2.3 points in three weeks as in-flight invoices settled. A 90-day check against a static "60.6" is measuring against a number that has since moved.

## Matched-window comparison [instrumented]

Recovery = a succeeded charge on the same invoice within N days of its first failed charge. Both cohorts truncated to the same N.

| Cohort | n (episodes) | Window | Recovery % (value) | Numerator / denominator |
|---|---|---|---|---|
| Post-launch (first fail ≥20 Aug) | 67 | 7 days | **52.5%** | A$9,167 / A$17,458 |
| Pre-launch (first fail Feb–Jul 2026) | 634 | 7 days | **28.7%** | A$57,030 / A$198,980 |
| Post-launch | 52 | 14 days | **51.5%** | A$6,891 / A$13,370 |
| Pre-launch | 634 | 14 days | **49.4%** | A$98,380 / A$198,980 |
| Post-launch | 14 | 21 days | **65.7%** | A$2,527 / A$3,844 |
| Pre-launch | 634 | 21 days | **55.6%** | A$110,547 / A$198,980 |

On an **episode-count** basis at 14 days: post-launch **25/52 = 48.1%**, pre-launch **309/634 = 48.7%**. Value and count bases disagree in sign — that alone says the gap is not real.

## Does it clear noise?

**No.** At 14 days the count-basis difference is −0.6 points (48.1% vs 48.7%); the 95% interval on 25/52 is roughly ±13.6 points, so anything from a 14-point fall to a 13-point rise fits the data. The 21-day cell (9/14 episodes) is too small to quote. **The one large gap — +23.8 points at 7 days (52.5% vs 28.7%) — is the retry schedule, not the emails:** the fixed schedule fires attempts on days 1 and 6, where Smart Retries' median gap to attempt #2 was 9.75 days. Earlier recovery is a cash-timing win; it says nothing about total recovery by day 56.

**Confounder:** emails moved 20 Aug, the retry schedule 24 Aug. No holdout — decisions-log r174 retired every one on 9 Sep — so nothing here is attributable to the emails alone. Ever.

## Deactivation timing [instrumented]

**Not yet observable.** Zero `billing_subscription_cancelled` / `actor_type = stripe_auto` rows exist for any subscription first failing on or after 24 Aug (99 episodes, max elapsed 21 days); the earliest reaches day 56 on **19 Oct 2026**. I also could **not reproduce** the spec's day-62.9 (n=50) pre-change median — `__interface_billing_events_recent` only holds from 16 Jun 2026, and its 14 deactivations median 23.5 days: window-truncated toward short episodes, not a competing measurement.

## What would make this callable

1. **19 Oct** — first post-change episode completes day 56; ~15 Nov for a 56-day read with usable n.
2. **Make the baseline a saved warehouse view, not a Slack quote,** so the bar re-reads on the same basis rather than against a frozen 60.6.
3. **Publish it as a cohort curve** (day 7/14/21/56) — every early read against a 56-day bar is truncation bias.
4. Email-level attribution stays unavailable without a new holdout.

**Sources.** No Stripe MCP on this account; the ClickHouse read-only MCP returned `No accessible organizations were found`. Everything above is the PostHog warehouse copy of Stripe — `stripe.charge`, `stripe.invoice`, `__interface_billing_events_recent`.
