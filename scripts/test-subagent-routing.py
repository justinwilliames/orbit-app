#!/usr/bin/env python3
"""SubagentStart routing: which drone a spawn's description lands on.

Runs scripts/subagent-start.sh --categorise, which prints the category and
registers nothing, so no app or daemon is needed.
"""
import json
import pathlib
import subprocess
import sys

HOOK = pathlib.Path(__file__).resolve().parent / "subagent-start.sh"

CASES = [
    # Writing goes to Echo; design and imagery stay with Nebula.
    ("Draft the launch email copy", "general-purpose", "echo"),
    ("Write the release notes", "general-purpose", "echo"),
    ("Design the header image", "general-purpose", "nebula"),
    ("anything", "writer", "echo"),
    ("anything", "designer", "nebula"),
    # Number work goes to Voyager, not Sentinel.
    ("Analyse the funnel metric by cohort", "general-purpose", "voyager"),
    ("Check significance and sample size", "general-purpose", "voyager"),
    # Lifecycle channels go to Iris; the verb decides "email copy".
    ("Build the Braze canvas for the nurture", "general-purpose", "iris"),
    ("Audit the email copy", "general-purpose", "iris"),
    ("Draft the email", "general-purpose", "echo"),
    ("Set up the SMS journey in HubSpot", "general-purpose", "iris"),
    # Whole words only.
    ("start the npm build", "general-purpose", "nova"),
    ("inspect the build", "general-purpose", "nova"),
    # A named drone beats every keyword.
    ("You are Iris. Draft the docs", "general-purpose", "iris"),
    # The explicit fallback: no term, no name.
    ("zzz qqq", "general-purpose", "atlas"),
    ("zzz qqq", "some-unknown-type", "unknown"),
]
NEVER = [
    ("start the npm build", {"nebula", "vector"}),
    ("inspect the spec", {"nebula"}),
    ("restart the parser", {"nebula"}),
]


def categorise(description, agent_type="general-purpose"):
    payload = json.dumps({"agent_id": "t1", "agent_type": agent_type, "description": description})
    out = subprocess.run([str(HOOK), "--categorise"], input=payload, capture_output=True, text=True, check=True)
    return json.loads(out.stdout)["category"]


def main():
    passed = failed = 0
    for text, agent_type, want in CASES:
        got = categorise(text, agent_type)
        if got == want:
            passed += 1
        else:
            failed += 1
            print(f"FAIL {text!r} ({agent_type}): expected {want}, got {got}")
    for text, banned in NEVER:
        got = categorise(text)
        if got in banned:
            failed += 1
            print(f"FAIL {text!r}: must not be {sorted(banned)}, got {got}")
        else:
            passed += 1
    print(f"subagent routing: {passed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
