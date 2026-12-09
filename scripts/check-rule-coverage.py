#!/usr/bin/env python3
"""Proves no rule was dropped when Orbit's installed docs were split into a short core plus reference files.

For every doc Orbit installs into ~/.claude, it reads the old copy from a git ref (default origin/main), splits it
into headings, table rows, code lines and sentences, and checks that each one still appears in the new core file or
in one of the reference files beside it (its reference/ folder). The words and their order must match. Case, commas,
colons, semicolons and full stops may differ, so moved text can take punctuation fixes. Link paths are compared
without their ../ prefixes. It prints every missing unit and exits 1 if there is any.

    python3 scripts/check-rule-coverage.py [--ref origin/main]
"""
import argparse
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
PAYLOAD = "macos/Pulsar/Sources/Resources/claude-integration"

# old file -> (new core file, folder holding its reference files, reference file name glob)
DOCS = {
    "ORCHESTRATOR.md": ("ORCHESTRATOR.md", "reference", "orchestrator-*.md"),
    "SKILL.md": ("SKILL.md", "reference", "pulsar-*.md"),
    "CANON.md": ("CANON.md", None, None),
    "orbit-team/SKILL.md": ("orbit-team/SKILL.md", "orbit-team/reference", "*.md"),
    "orbit-spawn/SKILL.md": ("orbit-spawn/SKILL.md", "orbit-spawn/reference", "*.md"),
    # Its reference folder lives only in the app payload: build-pulsar-app.sh copies skills/orbit-delegation/* flat.
    "skills/orbit-delegation/SKILL.md": ("skills/orbit-delegation/SKILL.md", f"{PAYLOAD}/skills/orbit-delegation/reference", "*.md"),
    f"{PAYLOAD}/skills/intelligent-delegation/SKILL.md": (
        f"{PAYLOAD}/skills/intelligent-delegation/SKILL.md", f"{PAYLOAD}/skills/intelligent-delegation/reference", "*.md"),
    f"{PAYLOAD}/skills/subagent-brief/SKILL.md": (
        f"{PAYLOAD}/skills/subagent-brief/SKILL.md", f"{PAYLOAD}/skills/subagent-brief/reference", "*.md"),
}


def norm(s):
    s = re.sub(r"\]\((?:\.\./)+", "](", s)
    return re.sub(r"\s+", " ", s).strip()


def loose(s):
    """For matching only: words and their order must survive, but a semicolon or colon may become a full stop, a
    comma may go, and a letter may change case."""
    s = re.sub(r"[;:,.]", " ", norm(s).lower())
    return re.sub(r"\s+", " ", s).strip()


def units(text):
    """Headings, table rows, code lines and sentences of each paragraph or list item."""
    out, block, fence = [], [], False

    def flush():
        if block:
            para = norm(" ".join(block))
            para = re.sub(r"^(?:[-*]|\d+\.)\s+", "", para)
            for sent in re.split(r"(?<=[.!?])\s+(?=[A-Z*`\"\[(])", para):
                if len(sent) > 3:
                    out.append(sent)
            block.clear()

    for line in text.split("\n"):
        s = line.strip()
        if s.startswith("```"):
            flush(); fence = not fence; continue
        if fence:
            if s:
                out.append(norm(s))
            continue
        if not s or s == "---":
            flush(); continue
        if s.startswith("#"):
            flush(); out.append(norm(s.lstrip("#"))); continue
        if s.startswith("|"):
            flush()
            if not re.match(r"^\|[-| :]+\|$", s):
                out.append(norm(s))
            continue
        if re.match(r"^(?:[-*]|\d+\.)\s", s):
            flush()
        block.append(s)
    flush()
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ref", default="origin/main")
    a = ap.parse_args()
    missing = total = 0
    for old_path, (core, ref_dir, pattern) in DOCS.items():
        new_files = [ROOT / core]
        if ref_dir:
            new_files += sorted((ROOT / ref_dir).glob(pattern))
        corpus = loose("\n".join(p.read_text() for p in new_files if p.exists()))
        old = subprocess.run(["git", "-C", str(ROOT), "show", f"{a.ref}:{old_path}"], capture_output=True, text=True,
                             check=True).stdout
        us = units(old)
        miss = [u for u in us if loose(u) not in corpus]
        total += len(us)
        missing += len(miss)
        refs = len(new_files) - 1
        print(f"{old_path} at {a.ref}: {len(us)} units, {len(miss)} missing (core + {refs} reference files)")
        for u in miss:
            print(f"  MISSING: {u[:160]}")
    print(f"---- {total} checked, {missing} missing")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())
