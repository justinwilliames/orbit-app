# Daemon session recovery

Pulsar detects stalled work in its existing LiveSessions feed. There is no
scheduled skill, new-session launcher, or special exemption for the Orchestrator.
Settings and onboarding expose **Recover stalled sessions automatically**, off
by default because continuation prompts use the user's account. Detection remains
on; evidence goes to the Orchestrator feeds and event log. Recovery and health
signals never create Needs you rows. Explicitly enabled recovery may show one
plain FYI line in Agents. Permission requests are never answered by recovery.

Transcript freshness comes only from the last timestamped `user` or `assistant`
conversation entry. A pending tool must be a `tool_use` with an ID in that entry,
with no later matching `tool_result`. Every later conversation entry replaces
pending state. File mtime, untimestamped lines (including
`artifact-autoreact-ledger`), and other record types cannot refresh this clock or
create a pending tool. Timestamped CLI lifecycle records may close a live-feed
row without advancing conversation freshness.

| Evidence | Behavior | Regression coverage |
| --- | --- | --- |
| Completed tool call and final assistant text, followed by fresh ledger writes | Idle; no hung-tool, spinning, or permission card | `testLatestConversationControlsPendingAndAgesDespiteFreshLedgerWrites` |
| Latest conversation entry is an unresolved assistant tool call at least ten minutes old | Hung-tool card only; no resume, interruption, or termination | `testPendingToolWithoutWriteTenMinutesIsCardOnly` and the ledger regression above |
| Recent witnessed process death during an unfinished turn | Resume only after provenance, ownership, permission, protection, and hourly-budget checks | `testOnlyWitnessedRecentMidTurnDeathResumes` |
| Live permission notification corroborated by a pending transcript call | Permission card only | `testPermissionRequiresTranscriptToolAwaitingPermissionAndIsCardOnly` |
| Recent repeated failures, reversals, or polling during an unfinished turn | Spinning card; optional confirmation when recovery is enabled | `SessionLoopRecoveryTests` |

The same conversation gate protects stall recovery, loop analysis, permission
corroboration, live-feed discovery, and the command-centre/map transcript
liveness fallbacks. Filesystem modification dates remain useful for detecting
changed files, but never establish conversation age. Hooks retain their own
lifecycle and permission evidence; they cannot invent or resolve transcript calls.

Recovery uses the bundled CLI when present, with `--resume <existing-id> -p` and
this exact nudge: “Continue from your plan. Check git status and your task list
first; report what you resumed.” Known safe permission modes are preserved;
unknown modes receive no override. Bypass modes are refused. No session seeding,
new session ID, permission answer, or desktop activation occurs.

The AnswerInbox delivery guard is shared: live desktop sessions cannot be
resumed, including desktop sessions originally launched by Pulsar. Other sessions
must have Pulsar launch provenance or ten minutes without live activity. Unknown
identity/activity cannot qualify. A final feed check defers if activity or a
permission prompt arrived while recovery was being prepared.

`~/.claude/pulsar/recovery.json` durably claims recovery attempts before
launching. Crash recovery has an hourly cooldown. Live hung-tool and permission
cards never resume or kill the owning CLI. Spinning confirmation cannot authorize
a resume against a live process; Stop it requires an explicit card click and a
fresh process identity check. Deliberate Stop is excluded from recovery.

Tests use temporary homes and injected CLI/process providers. The ledger
regressions cover cold reads with conversation entries outside the bounded tail,
subsequent ledger appends, fresh mtimes, and absent process owners. Fixtures use
generic text and do not read user transcripts.
