# Iris — investor-report read on August lifecycle work

> Sourced from Justin's own "Lifecycle & Retention - w/e ..." posts in #company-weekly-team-updates, quoted where load-bearing. Unsourced calls marked [judgement].

## GOOD — what genuinely stands up

Four programs shipped in August, closing real gaps in the retention stack: **Upgrade Recovery** (live 12 Aug), **Dunning** (live ~21 Aug — replaces Stripe's own failed-payment emails entirely), **Lapsed Free User Reactivation** (live ~23 Aug — 2,681 dormant free accounts), **Pause Win-back** (live ~26 Aug). *(Slack, Justin, w/e 16/23/30 Aug)*

Each has a specific commercial case, not vibes: Dunning is measured against a named external bar — 60.6% of failed-payment value recovered — instead of declaring itself a win on launch *(w/e 30 Aug)*. Pause Win-back targets a book where 34.2% of resumers already cancel within 30 days of coming back — a named leak, not a hunch *(w/e 30 Aug)*.

**But — [judgement, the sharp point for an investor]: these are BUILT, not WORKED, and Justin should say so before anyone asks.** None of the four has a performance read yet. Dunning's first checkpoint is 30 days out *(w/e 30 Aug)*. Pause Win-back's first cohort clears day 28 in late September *(w/e 30 Aug)*. Upgrade Recovery was still "too early to call" three-plus weeks live *(w/e 16 Aug)*. The one number that DOES stand up is older and adjacent, not from these four: 17 of 39 resumed pausers (43.6%) were still paying three months later *(w/e 16 Aug)* — real retained revenue, but that's the underlying pause mechanic, not the new Win-back layer built on top of it.

**What Justin can honestly claim:** Sophiie now owns its full retention funnel end-to-end — activation → upgrade → dunning → lapsed-free → pause → churn win-back (the last live 3 Sep, just outside August) — instead of leaning on Stripe's default dunning and near-zero organic reactivation. That's a real coverage win, provable independent of any single program's result. Lead with that, not with borrowed results.

## BAD — volunteer this before he's asked

August churn reads 5.71% actualised, but the headline (fully recorded) figure is trending 11.27%. Justin's own words, already said to the team: *"the low weekly readings are recording lag, not improvement."* *(Slack, Justin, w/e 13 Sep)*

This has a track record: July went 9.71% → 9.91% → 10.0% → 10.09% as late cancellations landed over four straight weeks *(w/e 23 Aug, 30 Aug, 6 Sep, 13 Sep)*. August is on the identical trajectory, earlier in it — and the mechanism is visible: the unprocessed cancellation-request queue grew from 56 to 80 orgs across those same four weeks *(w/e 13 Sep)*, growing, not draining, while the weekly number reads calm.

**For Jake:** an investor comparing August's 5.71% against a prior month's headline will read "churn improving." It isn't yet — it's the same eventual number, caught earlier in its settling process. Don't lead with 5.71%; lead with the 11.27% trend and say plainly it settles down, not stays where it is now.

## UGLY — the one thing that costs more if it surfaces later

**My pick: the 80-org unprocessed cancellation queue itself** — not the 34.2% pause-resumer cancel rate, not the pause-deferral read, not the MRR-definition change.

Why this beats the others: it's still getting *worse* (56→80 orgs, +43% in four weeks) while the number built on top of it reads calmer every week — the shape of a reporting failure, not a data quirk. The other three candidates are each contained to one metric. This one sits upstream of two headline numbers at once — it understates churn AND net MRR (33 outstanding requests alone back-date $8.6k into August's MRR, *w/e 6 Sep*). If this surfaces after an investor has already banked "churn is 5.71%," the story isn't "churn ran a bit hot" — it's "the number we were given for weeks wasn't the real one." That costs trust in every future report, not just this one.

**[judgement]** The fix is operational, not a caveat: whatever is slowing cancellation-request processing needs a named owner and needs to start shrinking before the next close, or this repeats monthly.

## The leadership-comms shape — spine only, no dates

1. **Lead with coverage, not results:** four programs shipped in August close named gaps in the funnel; the full stack (activation through churn win-back) now exists end-to-end for the first time.
2. **Be precise on status:** built and live, not yet measured — results follow once each program's own cohort completes its own cycle.
3. **Volunteer the churn picture unprompted:** the low weekly number is recording lag behind an unprocessed queue, not improvement — give the trending figure, not just the actualised one.
4. **Name the operational fix in flight:** the queue needs to shrink, not just get explained again next month.
5. **Close on the coverage story:** retention infrastructure exists now where it leaned on defaults in July — that's the durable claim; results are the follow-through.
