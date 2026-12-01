# Daemon session recovery

Pulsar detects stalled work in its existing LiveSessions feed. There is no
scheduled skill, new-session launcher, or special exemption for the Orchestrator.
Settings and onboarding expose **Recover stalled sessions automatically**, off
by default because continuation prompts use the user's account. Detection remains
on; Needs you shows the cause and a Resume button. Permission requests show an
Open session action and are never answered by recovery.

| Evidence | Recovery | Tests in `StallRecoveryTests.swift` |
| --- | --- | --- |
| CLI usage-limit message in assistant transcript, result, or launcher output | Resume same CLI ID at parsed reset + 2 minutes. Unknown reset requires manual action. | `testUsageLimitResumesSameSessionAtResetPlusTwoMinutes`, `testLimitWithoutResetRequiresManualResume`, `testResetClockUnderstandsTimezoneAndNoon` |
| Nonzero CLI exit, or exit/end with an unmatched tool call | One resume, then flag persistent failure | `testCrashNonzeroResumesOnceThenFlags`, `testExitedWithOpenToolIsCrashEvenWithZeroExit` |
| Unmatched tool call, no transcript writes or cumulative process CPU progress for 20 minutes | Recheck PID start identity and ancestry, terminate only CLI descendants, then resume | `testHungToolOnlyTerminatesDescendantsAndNeverOwningCLI`, `testBusyButQuietChildCPUResetsHungTimer`, `testTranscriptGrowthIncludingUntimedWritesResetsTimer` |
| PermissionRequest, permission notification, or explicit waiting state | Needs you only | `testPermissionPromptIsCardOnlyEvenForManualResume` |
| Ended turn with a pending `run_in_background` tool/task | Resume after 20 minutes without progress | `testBackgroundJobResumesOnlyAfterTurnEndedAndIdle`, `testTranscriptTracksToolsPlansBackgroundCompletionAndLimit` |
| Ended turn with pending `update_plan`/`TodoWrite` items or a recorded overnight plan | Resume after 20 minutes without progress | `testUnfinishedPlanAndOvernightPlanResume`, `testCompletedPlanAndNormalIdleNeverResume` |

Transcript writes (including partial or untimed lines), process birth, and
cumulative CPU advances reset the idle timer. Process identity comes from the
session CLI's own arguments/registry/open transcript. Only ancestry below that
PID supplies CPU and termination candidates; process names are never kill rules.
PostToolUse/Failure and permission hooks are installed with the Claude integration.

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

`~/.claude/pulsar/recovery.json` durably claims attempts before actions. Each
session has a 15-minute minimum between resumes and stops after three failed or
unresolved attempts. A successful process exit alone does not clear this budget;
new transcript evidence must show the work is no longer unfinished. Crashes get
only one attempt. Stuck cards are amber in Needs you. Deliberate Stop is excluded.
Every detection, resume intent/result, refusal, and descendant termination appends
a JSON line to `actions.log`; recovery labels also appear on session cards.

Additional safety tests cover off/manual mode, persisted cooldown/failure limits,
live desktop exclusion, unsafe permission modes, retained feed evidence, and the
absence of any non-resume CLI invocation. Default tests inject both CLI and
process tables. `PULSAR_RECOVERY_TEST=1` enables the separate real-CLI test: it
seeds one session in a temporary directory, injects an idle unfinished plan with
a tiny timeout, and observes one resume. It sends real Claude turns only when
explicitly enabled.
