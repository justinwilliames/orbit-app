#!/bin/bash
# subagent-delegation-primer — SubagentStart hook.
# Sub-agents never see SessionStart hooks, so they miss the delegation primer.
# This injects a short version so sub-agents granted NESTING actually fan out.
# Fails open: any problem -> exit 0 with no output.
command -v jq >/dev/null || exit 0
ctx="[intelligent-delegation — sub-agent]
Before you start: can your task split into 2+ independent parts that each need real work (over ~5 minutes or ~30K tokens of reading)?
- If your brief has a NESTING line that allows it: spawn those parts as sub-agents in ONE message so they run in parallel. Give each a disjoint file set and a full brief (persona, task, doctrine, authority, NESTING, verify, output). Wait for all of them, quote their evidence word for word, re-check one claim from each and pass up every failure.
- If your brief says NESTING: none: do the work yourself.
- No NESTING line: when the work divides, spawn 2 or 3 children per lead, three layers at most.
Working serially on divisible work needs a stated reason in your report. Live or outward actions (sends, Braze writes, Slack posts, pushes, deletes) never pass down to children."
jq -n --arg ctx "$ctx" '{hookSpecificOutput:{hookEventName:"SubagentStart",additionalContext:$ctx}}'
