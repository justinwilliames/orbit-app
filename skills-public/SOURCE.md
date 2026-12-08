# Public skills: where they come from

These skills are copied from the public skills repository. They feed the Echo, Vector and Pulsar skill packs.

- Repository: https://github.com/justinwilliames/skills
- Branch: main
- Commit: `dcf6e7aa5d743a19f707e29507262d58171c715e` (fetched 8 December 2026)
- Licence: MIT. The repository's licence is in `LICENSE` here. `advanced-prd-writer` and `okr-structuring` carry their own copy of the same licence.

## What was copied

| Skill | Home drone | Files |
|---|---|---|
| writing-craft | echo | SKILL.md |
| slack-writer | echo | SKILL.md, scripts/slop-check.sh |
| advanced-prd-writer | vector | SKILL.md, LICENSE, references/, templates/, gold/ |
| okr-structuring | vector | SKILL.md, LICENSE |
| operator-standard | pulsar | SKILL.md |
| verification-gates | pulsar | SKILL.md |
| challenge-before-build | pulsar | SKILL.md |
| context-discipline | pulsar | SKILL.md |

Each file here is a byte-for-byte copy of the file at that commit. Nothing was edited by hand. Each skill's README.md and .gitignore were left out, because they are install notes for the repository.

The home drone for each skill is set in `macos/Pulsar/Sources/Resources/claude-integration/toolkits/skill-map.json`, under `publicSkills`.

## How the packs differ from these copies

`scripts/build-toolkit-packs.py` adapts the copies when it writes the packs. These files stay as they are. The build:

- removes the "Sync home" footer and the "Maintainer: (name)." sentence, which name the owner and his home folders;
- rewrites links to a sibling skill to that skill's file in the same pack, or to plain text when the sibling is in another pack or not copied;
- rewrites a skill's own support files to the folder the pack keeps them in, such as `advanced-prd-writer/references/`;
- ships markdown only. `slack-writer/scripts/slop-check.sh` and the licence files are not in any pack.

The build then scans every pack file against `scripts/pack-denylist.json` and fails on any owner name, home path or employer name.

## Updating

Fetch the same files at a newer commit, replace them here, update the commit above and run `python3 scripts/build-toolkit-packs.py`. Copy only from the public repository, never from a personal skills folder.
