#!/usr/bin/env python3
"""Build each drone's skill pack from mcp/skills, using toolkits/skill-map.json.

A pack is the set of skills one drone loads. Only drones that have a toolkit in
toolkits.json get a pack written, so no drone carries all of the skills.

    python3 scripts/build-toolkit-packs.py           # write the packs
    python3 scripts/build-toolkit-packs.py --check   # fail if a pack is out of date
    python3 scripts/build-toolkit-packs.py --tools   # print the engine tools each pack's skills name

The packs are committed so the app and its tests work without a build step.
"""
import json
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SKILLS = ROOT / "mcp" / "skills"
TOOLKITS_DIR = ROOT / "macos" / "Pulsar" / "Sources" / "Resources" / "claude-integration" / "toolkits"
PACKS = TOOLKITS_DIR / "packs"


def description(text):
    """Return a skill's front-matter description as one line."""
    match = re.search(r"^---\n(.*?)\n---", text, re.S)
    if not match:
        return ""
    lines = match.group(1).splitlines()
    for i, line in enumerate(lines):
        if line.startswith("description:"):
            value = line[len("description:"):].strip()
            if value in (">", ">-", "|", "|-"):
                body = []
                for follow in lines[i + 1:]:
                    if follow and not follow.startswith((" ", "\t")):
                        break
                    body.append(follow.strip())
                value = " ".join(b for b in body if b)
            return value.strip().strip('"')
    return ""


def load():
    skill_map = json.loads((TOOLKITS_DIR / "skill-map.json").read_text())["skills"]
    toolkits = json.loads((TOOLKITS_DIR / "toolkits.json").read_text())["toolkits"]
    return skill_map, toolkits


def pack_skills(skill_map, drone):
    return sorted(name for name, row in skill_map.items() if row["drone"] in (drone, "shared"))


def render(skill_map, toolkits):
    """Return {relative path: text} for every pack file."""
    files = {}
    for kit in toolkits:
        drone = kit["pack"]
        names = pack_skills(skill_map, drone)
        rows = []
        for name in names:
            text = (SKILLS / f"{name}.md").read_text()
            files[f"{drone}/{name}.md"] = text
            summary = description(text)
            if len(summary) > 220:
                summary = summary[:217].rstrip() + "..."
            rows.append(f"- `{name}.md`: {summary}")
        files[f"{drone}/INDEX.md"] = "\n".join([
            f"# {kit['title']} pack ({drone})",
            "",
            "These are the skills for this drone's work. Pick the one that matches the task,",
            "read it in full and follow it. Skills for other drones are not in this pack.",
            "",
            "Source: the Orbit engine skills in `mcp/skills` (MIT licence). Built by",
            "`scripts/build-toolkit-packs.py`; do not edit these copies by hand.",
            "",
            *rows,
            "",
        ])
    return files


def main():
    skill_map, toolkits = load()
    files = render(skill_map, toolkits)
    if "--tools" in sys.argv:
        for kit in toolkits:
            text = "".join(files[p] for p in files if p.startswith(kit["pack"] + "/"))
            print(kit["id"], sorted(set(re.findall(r"\borbit_[a-z_]+", text))))
        return 0
    if "--check" in sys.argv:
        stale = [p for p, t in files.items() if not (PACKS / p).is_file() or (PACKS / p).read_text() != t]
        known = {str(p.relative_to(PACKS)) for p in PACKS.rglob("*.md")} if PACKS.exists() else set()
        stale += sorted(known - set(files))
        if stale:
            print("Packs out of date, run scripts/build-toolkit-packs.py:", *stale, sep="\n  ")
            return 1
        print(f"Packs up to date: {len(files)} files.")
        return 0
    if PACKS.exists():
        shutil.rmtree(PACKS)
    for rel, text in files.items():
        path = PACKS / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    print(f"Wrote {len(files)} pack files to {PACKS.relative_to(ROOT)}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
