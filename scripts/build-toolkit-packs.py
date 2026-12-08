#!/usr/bin/env python3
"""Build each drone's skill pack, using toolkits/skill-map.json.

A pack is the set of skills one drone loads. Skills come from two places:

- engine: the Orbit engine skills in mcp/skills (the "skills" rows of the map);
- public: skills vendored from the public skills repository into skills-public
  (the "publicSkills" rows; see skills-public/SOURCE.md).

Only drones that have a toolkit in toolkits.json get a pack written, so no drone
carries all of the skills.

    python3 scripts/build-toolkit-packs.py                 # write the packs
    python3 scripts/build-toolkit-packs.py --check         # fail if a pack is out of date or fails hygiene
    python3 scripts/build-toolkit-packs.py --check --packs DIR   # check another packs folder
    python3 scripts/build-toolkit-packs.py --tools         # print the engine tools each pack's skills name

Public skills are copied byte for byte from upstream into skills-public. The
build, not a hand edit, makes them fit a pack:

- it drops the "Sync home" footer and the "Maintainer: <name>." sentence;
- it rewrites links to sibling skills (../<name>/SKILL.md) to the pack's flat
  <name>.md when that skill is in the same pack, and to plain text when not;
- it rewrites a skill's own support files (references/, templates/, gold/) to
  <name>/<path>, where the pack keeps them, and ~/.claude/skills/<name>/ to <name>/.

Only markdown ships. Scripts and licence files stay in skills-public.

Every write and every --check also scans every pack file against
scripts/pack-denylist.json (owner names, home paths, employer names) and fails
on a match. The packs are committed so the app and its tests work without a
build step.

The list stores words only as SHA-256 hashes of the lowercased word, so the
public repo never names them. The scan splits text into word tokens, lowercases
them and hashes each piece of a stored length, then compares.

--repo [folder] scans every tracked file of the repository (or every file under
folder) outside macos/Pulsar/Vendor for the words with scope "repo" (employer
names) and fails on a match. CI runs it so an employer name cannot come back.
--denylist <file> reads another list (the tests use a fake hashed word).
"""
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SKILLS = ROOT / "mcp" / "skills"
PUBLIC = ROOT / "skills-public"
DENYLIST = ROOT / "scripts" / "pack-denylist.json"
TOOLKITS_DIR = ROOT / "macos" / "Pulsar" / "Sources" / "Resources" / "claude-integration" / "toolkits"
PACKS = TOOLKITS_DIR / "packs"
SUPPORT_DIRS = ("references", "templates", "gold")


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
    doc = json.loads((TOOLKITS_DIR / "skill-map.json").read_text())
    toolkits = json.loads((TOOLKITS_DIR / "toolkits.json").read_text())["toolkits"]
    rows = {name: {**row, "source": "engine"} for name, row in doc["skills"].items()}
    for name, row in doc.get("publicSkills", {}).items():
        if name in rows:
            raise SystemExit(f"skill-map.json: {name} is both an engine skill and a public skill")
        rows[name] = {**row, "source": "public"}
    return rows, toolkits


def pack_skills(skill_map, drone):
    return sorted(name for name, row in skill_map.items() if row["drone"] in (drone, "shared"))


def support_files(name):
    """A public skill's markdown support files, as paths relative to its folder."""
    folder = PUBLIC / name
    return sorted(p.relative_to(folder).as_posix() for d in SUPPORT_DIRS for p in (folder / d).rglob("*.md"))


def adapt_public(text, name, own, in_pack):
    """Make a vendored public skill file fit the flat pack layout."""
    text = re.sub(r"(?m)^## Sync home[ \t]*\n", "", text)
    text = re.sub(r"(?m)^Sync home:.*\n?", "", text)
    text = re.sub(r"\s*Maintainer: [^.*\n]+\.", "", text)
    text = re.sub(r"~/\.claude/skills/([a-z0-9-]+)/", r"\1/", text)

    def link(match):
        label, target = match.group(1), match.group(2)
        return f"[{label}]({target}.md)" if target in in_pack else label
    text = re.sub(r"\[([^\]]+)\]\(\.\./([a-z0-9-]+)/SKILL\.md\)", link, text)
    for rel in own:
        text = re.sub(r"(?<![\w/])" + re.escape(rel), f"{name}/{rel}", text)
    text = re.sub(r"\n{3,}", "\n\n", text).rstrip()
    while text.endswith("---"):
        text = text[:-3].rstrip()
    return text + "\n"


def skill_files(name, row, in_pack):
    """Return ({relative path in pack: text}, main text) for one skill."""
    if row["source"] == "engine":
        text = (SKILLS / f"{name}.md").read_text()
        return {f"{name}.md": text}, text
    own = support_files(name)
    main = adapt_public((PUBLIC / name / "SKILL.md").read_text(), name, own, in_pack)
    files = {f"{name}.md": main}
    for rel in own:
        files[f"{name}/{rel}"] = adapt_public((PUBLIC / name / rel).read_text(), name, own, in_pack)
    return files, main


def render(skill_map, toolkits):
    """Return {relative path: text} for every pack file."""
    files = {}
    for kit in toolkits:
        drone = kit["pack"]
        names = pack_skills(skill_map, drone)
        rows = []
        for name in names:
            row = skill_map[name]
            own, main = skill_files(name, row, set(names))
            files.update({f"{drone}/{rel}": text for rel, text in own.items()})
            summary = description(main)
            if len(summary) > 220:
                summary = summary[:217].rstrip() + "..."
            extra = f" Support files are in `{name}/`." if len(own) > 1 else ""
            rows.append(f"- `{name}.md` ({row['source']}): {summary}{extra}")
        files[f"{drone}/INDEX.md"] = "\n".join([
            f"# {kit['title']} pack ({drone})",
            "",
            "These are the skills for this drone's work. Pick the one that matches the task,",
            "read it in full and follow it. Skills for other drones are not in this pack.",
            "",
            "Sources, shown after each skill: `engine` is the Orbit engine skills in `mcp/skills`",
            "(MIT licence). `public` is the public skills repository, vendored in `skills-public`",
            "(MIT licence; `skills-public/SOURCE.md` names the commit). Built by",
            "`scripts/build-toolkit-packs.py`; do not edit these copies by hand.",
            "",
            *rows,
            "",
        ])
    return files


VENDOR = "macos/Pulsar/Vendor/"
TOKEN = re.compile(r"\w+")


def denylist(path=None):
    """Return (hashed word rows, compiled regex rules) from the denylist file."""
    data = json.loads((path or DENYLIST).read_text())
    words = data.get("hashedWords", [])
    rules = [(re.compile(r["pattern"], re.I if r.get("ignoreCase") else 0), r["why"]) for r in data.get("patterns", [])]
    return words, rules


class WordMatcher:
    """Find hashed words in text without the words themselves.

    A token matches a row when a piece of the token with the row's length hashes
    to the row's sha256 and sits where the row's match mode allows: the whole
    token (word), its start (prefix) or anywhere (substring)."""

    def __init__(self, rows):
        self.rows = {}
        for r in rows:
            self.rows.setdefault((r["sha256"], int(r["length"])), []).append(r)
        self.lengths = sorted({int(r["length"]) for r in rows})
        self.cache = {}

    def token_hits(self, token):
        token = token.lower()
        if token in self.cache:
            return self.cache[token]
        hits = []
        for n in self.lengths:
            for start in range(0, len(token) - n + 1):
                digest = hashlib.sha256(token[start:start + n].encode()).hexdigest()
                for r in self.rows.get((digest, n), ()):
                    mode = r.get("match", "substring")
                    if mode == "substring" or (start == 0 and (mode == "prefix" or n == len(token))):
                        hits.append(r["why"])
        self.cache[token] = hits
        return hits

    def line_hits(self, line):
        return [why for token in TOKEN.findall(line) for why in self.token_hits(token)]


def hygiene(files, path=None):
    """Return one line per denylisted match in {relative path: text}."""
    words, rules = denylist(path)
    matcher = WordMatcher(words)
    hits = []
    for rel in sorted(files):
        for number, line in enumerate(files[rel].splitlines(), 1):
            for why in sorted(set(matcher.line_hits(line))):
                hits.append(f"{rel}:{number}: {why} (hashed word)")
            for rule, why in rules:
                if rule.search(line):
                    hits.append(f"{rel}:{number}: {why} ({rule.pattern})")
    return hits


def repo_files(root):
    """Tracked files when root is a git checkout, else every file under root."""
    listed = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True)
    if listed.returncode == 0 and listed.stdout:
        return [n for n in listed.stdout.decode().split("\0") if n]
    return [p.relative_to(root).as_posix() for p in sorted(root.rglob("*")) if p.is_file() and ".git" not in p.parts]


def repo_hygiene(root, path=None):
    """Return one line per scope "repo" word found outside the Vendor folder."""
    words, _ = denylist(path)
    matcher = WordMatcher([r for r in words if r.get("scope") == "repo"])
    hits = []
    for rel in repo_files(root):
        if rel.startswith(VENDOR):
            continue
        file = root / rel
        if not file.is_file():
            continue
        data = file.read_bytes()
        if b"\0" in data[:8192]:
            continue
        text = data.decode("utf-8", errors="replace")
        if not any(matcher.token_hits(t) for t in set(TOKEN.findall(text))):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            for why in sorted(set(matcher.line_hits(line))):
                hits.append(f"{rel}:{number}: {why} (hashed word)")
    return hits


def read_folder(folder):
    out = {}
    for p in sorted(folder.rglob("*")):
        if p.is_file() and not p.name.startswith("."):
            try:
                out[p.relative_to(folder).as_posix()] = p.read_text()
            except UnicodeDecodeError:
                out[p.relative_to(folder).as_posix()] = p.read_bytes().decode("latin-1")
    return out


def main():
    args = sys.argv[1:]
    listed = Path(args[args.index("--denylist") + 1]).resolve() if "--denylist" in args else None
    if "--repo" in args:
        after = args[args.index("--repo") + 1:]
        root = Path(after[0]).resolve() if after and not after[0].startswith("--") else ROOT
        hits = repo_hygiene(root, listed)
        if hits:
            print("Hygiene check failed: the repository names an employer outside macos/Pulsar/Vendor:", *hits, sep="\n  ")
            return 1
        print(f"Repository clean: no denylisted employer name outside macos/Pulsar/Vendor ({root.name}).")
        return 0
    packs = Path(args[args.index("--packs") + 1]).resolve() if "--packs" in args else PACKS
    skill_map, toolkits = load()
    files = render(skill_map, toolkits)
    if "--tools" in args:
        for kit in toolkits:
            text = "".join(files[p] for p in files if p.startswith(kit["pack"] + "/"))
            print(kit["id"], sorted(set(re.findall(r"\borbit_[a-z_]+", text))))
        return 0
    if "--check" in args:
        on_disk = read_folder(packs) if packs.exists() else {}
        hits = hygiene(on_disk, listed)
        if hits:
            print("Hygiene check failed: pack files name a person, a home path or an employer:", *hits, sep="\n  ")
            return 1
        stale = [p for p, t in files.items() if on_disk.get(p) != t]
        stale += sorted(set(on_disk) - set(files))
        if stale:
            print("Packs out of date, run scripts/build-toolkit-packs.py:", *stale, sep="\n  ")
            return 1
        print(f"Packs up to date and clean: {len(files)} files.")
        return 0
    hits = hygiene(files, listed)
    if hits:
        print("Hygiene check failed, no packs written: the sources name a person, a home path or an employer:", *hits, sep="\n  ")
        return 1
    if packs.exists():
        shutil.rmtree(packs)
    for rel, text in files.items():
        path = packs / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    print(f"Wrote {len(files)} pack files to {packs.relative_to(ROOT) if packs.is_relative_to(ROOT) else packs}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
