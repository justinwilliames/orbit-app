# CLI chat parity: remaining gaps (Stream C, 11 Dec 2026)

Baseline: `origin/main` at a3adc1f. Line numbers are on that commit unless marked "PR". CLI ground truth: Claude Code 2.1.334 on this Mac (`claude --help`, plus two local-only `-p` probes of `/cost` and `/context` that made no model call: `total_cost_usd: 0`, `num_turns: 0`).

Tags: [instrumented] = checked by a probe, a test or a code read with the cited line. [judgement] = my assessment without a live run.

Status key: yes / partial / no.

## Already at parity (for the record)

| CLI feature | Chat today | Evidence | Tag |
|---|---|---|---|
| Streaming reply, markdown, code blocks | yes | `ChatMarkdownBlocks.swift`, `ChatMarkdownView.swift`; PR #7 | [instrumented] |
| Interrupt (Esc) | yes | `ChatComposerView.swift:179` keyCode 53; `NativeChatModel.swift:584` `interrupt()` | [instrumented] |
| Queue while busy | yes | `NativeChatModel.swift:213` | [instrumented] |
| `--model` / `--effort` (and `/model`, `/effort`) | yes | `ChatModelPicker.swift:6-12`; `ChatTransport.swift:154-155` | [instrumented] |
| Image paste / drop / pick | yes | `ChatImageAttach.swift:29`; PR #6 | [instrumented] |
| Files by path | yes | `ChatAttachFiles.swift:134` | [instrumented] |
| `--resume` / `--continue`, history list, search | yes | `ChatTransport.swift:180`; `ChatHistory.swift:77`; `ChatConversationStore.swift:96` | [instrumented] |
| Fork (`--fork-session`, `--resume-session-at`) | yes | `ClaudeCodeProvider.swift:65`; `NativeChatModel.swift:748` | [instrumented] |
| Permission prompts (one-shot allow / deny) | yes | `NativeChatModel.swift:551`; `ChatTransport.swift:176` | [instrumented] |
| Tool activity lines | yes | `ChatToolActivity.swift:17-26` | [instrumented] |
| Usage-limit handling | yes | `NativeChatModel.swift:600`; `ChatComposerView.swift:248` | [instrumented] |
| Export conversation | yes | `ChatHistoryView.swift:235` (Markdown) | [instrumented] |

## Gap list

| # | CLI feature | Chat support today | Evidence | Priority | Effort | Tag |
|---|---|---|---|---|---|---|
| 1 | Claude Code slash commands and skills (`/compact`, `/context`, `/usage`, `/mcp`, `/review`, plugin skills) | partial: typing one sends it as text, but the menu offers only the app's five (`/new /model /effort /clear /help`), and in PTY mode the transcript showed `<command-name>` tags and never ended the turn | `ChatSlashCommands.swift:12-18`; `NativeChatModel.swift:358-399` (no local-command handling) | P0 | S | [instrumented] **Done in PR 1** |
| 2 | `/compact` result and auto-compaction | no: the compaction summary renders as a giant user bubble; `compact_boundary` ignored | `NativeChatModel.swift:360` guard has no `isCompactSummary` check | P0 | S | [instrumented] **Done in PR 1** |
| 3 | Context-window meter (CLI status line, "context left until auto-compact") | no: `usage` / `modelUsage` in results and transcript records are ignored | `NativeChatModel.swift:476` (`result` handler reads no usage) | P1 | M | [instrumented] **Done in PR 2** |
| 4 | Session cost / usage (`/cost`, `/usage`) | partial after PR 1 (the command runs and prints); no persistent cost readout | `total_cost_usd` unread, `NativeChatModel.swift:476` | P2 | S | [instrumented] |
| 5 | Permission modes: plan mode, acceptEdits, Shift-Tab cycling | no: mode hard-coded to `default` | `ChatTransport.swift:168`; `ChatRemoteTransport.swift:50` | P1 | L | [judgement]: the PTY path's plan-approval menu is not a recognised one-shot choice, so it would fail closed (Escape). Needs a live trial before shipping. |
| 6 | `AskUserQuestion` tool answers | no: no renderer; arrives as a generic permission or tool row | no match for `AskUserQuestion` in `Sources/Chat` | P1 | M | [judgement] |
| 7 | `@file` mentions with completion | no | no `@` completion in `ChatComposerView.swift:175-184` key handling | P2 | M | [judgement]: lower value while the chat's working folder is the fixed `orchestrator-chat` folder |
| 8 | Extra folders (`--add-dir`) / choose working directory | no | not in `ChatTransport.swift:150-182` (launch options and `arguments`, line 165) | P2 | M | [instrumented] |
| 9 | MCP server list and status (`/mcp`) | partial after PR 1 (`/mcp` runs as text); init's `mcp_servers` (name, status incl. `needs-auth`) unread | `NativeChatModel.swift:432` reads only `tools` | P2 | S | [instrumented] |
| 10 | Hook feedback (blocked tool, hook messages) | no: `hook_started` / `hook_response` system events ignored | probe saw 6 `hook_started` + 6 `hook_response` before init; no handler | P2 | S | [instrumented] |
| 11 | Subagent / Task progress | partial: one "Starting a helper agent" line; sidechain records dropped | `ChatToolActivity.swift:26`; `NativeChatModel.swift:360` (`isSidechain`) | P2 | M | [instrumented] |
| 12 | Background tasks (`run_in_background`, Monitor, `/tasks`) | no | no handling in `Sources/Chat` | P3 | L | [judgement] |
| 13 | Thinking display | partial: label "Thinking" only | `NativeChatModel.swift:448` | P3 | S | [instrumented]: transcript thinking blocks on this Mac are empty (0 chars), so there is little text to show |
| 14 | Todo / task checklist rendering | no, raw JSON in the tool row | `ChatMessageList.swift:268-281` | P3 | S | [instrumented]: `TodoWrite` is absent from this CLI's `-p` tool list, so low value today |
| 15 | `/clear` semantics | differs: the app's `/clear` clears the draft; the CLI's starts a new conversation (the app's `/new`) | `ChatSlashCommands.swift:16` | P3 | S | [instrumented] |
| 16 | Prompt history recall (Up arrow / Ctrl-R) | no: Up only drives the slash menu | `ChatComposerView.swift:184` | P3 | S | [instrumented] |
| 17 | Rewind / checkpoints (`/rewind`, Esc Esc) | no | not present | P3 | L | [judgement] |
| 18 | Select text across blocks | no (known limit from PR #7) | PR #7 body, "Known limits" | P3 | M | [instrumented] |
| 19 | Terminal-only commands (`/doctor`, `/color`, `/focus`, `/reload-plugins`) | intentionally hidden | CLI reports them in `terminal_slash_commands`; PR 1 filters them | n/a | n/a | [instrumented] |
| 20 | Choosing the chat provider (Codex vs Claude Code) | no: Stream A's PR #17 adds `Sources/Chat/CodexExecProvider.swift`, but `NativeChatModel` hard-codes its provider (`var provider: any ChatProvider { claude }`, `NativeChatModel.swift:69`) and still parses Claude stream-json itself, so nothing can select Codex | `NativeChatModel.swift:69`; PR #10 body "the model does not consume ChatProviderEvents yet" | P1 | M for an additive picker hook (setting plus provider switch in the model, Codex capabilities hide model/effort); L for full event-driven rendering through `ChatProviderEvent` | [instrumented] |

## Built in this pass

- #21 `nova/chat-parity-cli-commands`: rows 1, 2 (and partial 4, 9 through the menu).
- #22 `nova/chat-parity-context-meter`: row 3.

## Top 10 left, by priority

1. Permission modes and plan mode (row 5), P1, needs a live PTY trial.
1a. Provider selection hook for Codex (row 20), P1, effort M.
2. `AskUserQuestion` answers (row 6), P1.
3. Session cost readout (row 4), P2.
4. MCP status panel from init (row 9), P2.
5. Hook feedback lines (row 10), P2.
6. Subagent progress (row 11), P2.
7. `@file` mentions (row 7), P2.
8. Extra folders / working directory (row 8), P2.
9. Prompt history recall (row 16), P3.
10. `/clear` naming parity (row 15), P3.
