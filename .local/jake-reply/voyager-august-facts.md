# August 2026 — lifecycle facts with receipts
Voyager · pulled 14 Sep 2026 · Braze workspace `Sophiie` `69cb33cdfb1256005f06fba4` · PostHog project 103224

## 1. What went live in August (1–31 Aug, Brisbane)

| Program | Program or one-off | Live date | Evidence | August outcome |
|---|---|---|---|---|
| **Abandoned Cart** (Slack name: "Upgrade Recovery") | Program. **v2 relaunch** — v1 live since 23 Jun | Wed 12 Aug | `get_canvas_details` `7677738b…`, `first_entry 2026-08-12T10:00Z`; Slack 16 Aug "live since 12 Aug" | 16 entries all month (`get_canvas_data_summary`, 2 windows); 11 emails, 3 unique opens, 2 unique clicks |
| **Dunning** | Program. First time Braze owned dunning (v1 was an archived draft that never sent) | Thu 20 Aug | `get_canvas_details` `60698561…`: `first_entry 2026-08-20T07:00Z`; PRD `went_live`: "Stripe's own dunning emails were switched OFF in the same pass" | 20–31 Aug: **103 entries, 201 emails**, 104 unique opens, 18 unique clicks, 0 bounces (step breakdown) |
| **Lapsed Free User Reactivation** | Program, net-new | Fri 21 Aug | `5ccad9fd…`: `first_entry 2026-08-20T23:00Z` = 21 Aug 09:00 Brisbane; Slack 23 Aug "First sends landed Friday" | 21 Aug–1 Sep: **1,200 entries, 2,473 emails**, 835 unique opens, 47 unique clicks. **$0 revenue, 0 primary conversions** |
| **Pause Win-back** | Program, net-new | Wed 26 Aug | `1f3eeb0f…`: `first_entry 2026-08-26T01:00Z`; Slack 30 Aug "went live Wednesday" | **140 entries, ZERO emails sent in August** — every step returns `messages: null` for 19 Aug–1 Sep. First sends 1–14 Sep: 249 emails, 111 unique opens, 3 unique clicks |
| Sophiie Live webinar invite | **ONE-OFF SEND**, programme predates Aug | Thu 27 Aug | Braze `76f66327…`: `time_based`, `first_entry = last_entry = 2026-08-27T03:00Z` | 8,443 entries, **8,355 emails**, 3,303 unique opens (40% of delivered), 501 unique clicks |
| New Dashboard Announcement | ONE-OFF — **JULY** | Wed 29 Jul | PRD: "Entry fired once at 2026-07-29T00:00:00Z"; final wave 2 Aug | Excluded |
| Activation v2 · Pause Resumption Reminder v2 | Rebuilds of June programs | 10 Aug — **contested** (decisions-log L3178 and Slack 9 Aug both say 6 Aug) | PRD `braze_canvas_id_corrected`, 20 Aug REST readback | Not new launches |
| Churn Win-back · Feature Adoption | — | 3 Sep / not yet (`live-pending`, `enabled:false`) | PRD frontmatter, readback 14 Sep | Out of scope |

**The four holds, with one asterisk.** Dunning, Lapsed Free and Pause Win-back are genuinely new; Abandoned Cart is a **v2 relaunch**. Say "four programs, one of them a rebuild."

## 2. What they did — honestly

Two of the four launched too late to have a result: Pause Win-back sent **nothing** before 31 Aug; Abandoned Cart took 16 entries. Dunning is the only real August read, and the only one that replaced an external sender. Lapsed Free delivered reach and **$0**.

**⚠ Every Braze "revenue"/"conversion" figure is conversion-window attribution, not causality.** Holdouts were retired on 9 Sep (decisions-log r174), so there is no control to difference against. The brain's own rule: "Never present this canvas's revenue as campaign-driven." **Do not put the webinar's $40,473 in an investor report.**

## 3. The August metrics, re-verified today

| Metric | Justin's quoted figure + date | Today's figure (14 Sep) | Command / source | Settled? |
|---|---|---|---|---|
| **Aug net new MRR** | +$10.3k (6 Sep); ~+$4.8k settled | **+A$2,684.75** — new $34,880, churned $32,195, 162 new orgs / 124 churned, `fx_missing_rows 0` | `call data-catalog-metric-run {"name":"net_new_mrr"}` — the only **approved, non-drifted** governed metric for this | **Moved against us.** Below even his settled estimate |
| Aug MRR, **stock** basis | — | **−A$13,420.89** (265,927 → 252,506) | `sum(mrr_cents) FROM __interface_org_lifecycle_daily_snapshot WHERE lifecycle_state='paying' GROUP BY snapshot_date, currency` | Different measure — includes contraction the governed metric excludes by decision. **Both true; never blend** |
| **Aug churn** | 5.36% (6 Sep) → 5.71% (13 Sep); headline 11.27–11.56% | **6.74%** (71 orgs / 1,054 paying @1 Aug) on the canonical event stream; 4.93% cohort-restricted; 9.39% all-transitions | `SELECT toStartOfMonth(event_ts), uniq(org_id) FROM __interface_churn_events GROUP BY m` → Aug 71, Jul 118. Denominator 1,054 = `countIf(lifecycle_state='paying')` @1 Aug (row below). Two snapshot variants gave 52 and 99 | **Still moving, ungoverned** — three defensible answers, none match the quote |
| Jul churn | 9.71 → 9.91 → 10.09% | **11.35%** (118/1,040) events; 11.25% snapshot-wide; 7.50% cohort | Same two queries — July reconciles to 1 org (118 vs 117) | Near-settled |
| Activation, new in Aug | 160 (vs Jul 187) | **95** (vs Jul 125) | `lagInFrame(is_activated) … WHERE is_activated=1 AND prev=0` on the daily snapshot | **Does not reconcile** — ~60% of quote |
| Activation, cumulative | 1,359 | **1,354** @13 Sep | `countIf(is_activated=1)` | Close |
| Paying base | +39 Aug vs +15 Jul | **+39** (1,054→1,093) and **+15** (1,038→1,053) | `countIf(lifecycle_state='paying')` at month bounds | **Confirmed** |
| Paying orgs / MRR now | "1,092 active paying orgs" (30 Aug) | **1,102 orgs, A$274,583.52**, fx 2026-09-13, 0 orgs without rate | `call data-catalog-metric-run {"name":"current_mrr"}` | Settled |
| Pauses in Aug | 216 taken / 111 paused / 44 repaying / 49 cancelled | **129 events, 127 orgs**; 113 paused now | `__lifecycle_hist_29_paused_events WHERE event_ts in Aug`; `GROUP BY lifecycle_state, lifecycle_sub_state` → `paused 113` | **Does not reconcile** — no source for 216 |
| Cancellation queue | 56 → 80 in four weeks | **68 cancel_requested + 13 cancel_scheduled = 81** | State distribution above; `data-catalog-metric-run cancel_scheduled_active` → 13. Snapshot series reproduced 56 @23 Aug → 80 @13 Sep exactly | **Confirmed, still climbing** |

## 4. What I could not verify

- **Justin's 6 Sep and 13 Sep reads themselves.** `__interface_org_lifecycle_daily_snapshot` is rewritten in place when cancellations back-date; `source_fetched_at` is sync time, not effective date. No bitemporal column exists.
- **"216 pauses taken."** `__lifecycle_hist_29_paused_events` and `__interface_billing_events_recent` both return 129 events / 127 orgs for August. No third source found.
- **A governed churn or activation definition.** `call metric-list {}` returns exactly three approved metrics: `net_new_mrr`, `current_mrr`, `cancel_scheduled_active`. **Churn and activation are ungoverned** — that is the root cause of the movement, not sloppiness.
- **Whether Pause Win-back sending nothing in August was intended.** Entries exist, no `messages` rows; I did not open the delay-step config.
- **Braze causality** — impossible by construction: r174 retired every holdout.

## 5. The hardest fact

**August net new MRR.** Quoted +$10.3k on 6 Sep, softened to ~+$4.8k, and the approved governed metric reads **+A$2,684.75 today**. I cannot prove the 6 Sep quote used this same basis — no as-of column survives — so read that as a direction, not a clean 74% fall. The direction is not in doubt: the cancellation queue climbed 56 → 81 and keeps back-dating into August. Expect **below +$1k, possibly negative**, by the time an investor reads it.
