# Release Checklist

## Before Release

- Pull latest `main` and confirm no unexpected local changes
- Run smoke checks:
  - `bash -n scripts/say.sh scripts/warm-cache.sh`
  - Build the app cleanly: `scripts/build-pulsar-app.sh`
  - Resource bundles are inside the app: `scripts/check-app-resources.sh macos/Pulsar/build/Orbit.app`
    (the build runs it too; the DMG job runs it again before making the .dmg)
  - Launch the built app away from the build machine's `.build` folder and confirm it stays up.
    A launch on the runner Mac can hide a missing `Pulsar_Pulsar.bundle`, because `Bundle.module`
    falls back to that machine's `.build` path (v0.0.9 to v0.0.11 crashed everywhere else).
- Verify path traversal protection for portraits still holds
- Confirm no secrets are committed:
  - `.env` is ignored
  - No API keys in tracked files
- Ensure generated artifacts are excluded:
  - `cache/` contains only `.gitkeep`
- Review docs for accuracy:
  - `README.md`
  - `CLAUDE.md`
  - `SKILL.md`
  - `SECURITY.md`
  - `docs/SETUP_MAC.md`
- Confirm executable bits on scripts:
  - `scripts/say.sh`

## Release

- Create a version tag: `git tag vX.Y.Z`
- Push code and tags: `git push origin main --tags`
- Create GitHub release notes from tag

## After Release

- Download the released .dmg and confirm `Orbit.app/Contents/Resources` holds `Pulsar_Pulsar.bundle` and `Misaki_Misaki.bundle`
- Sanity test install from a fresh clone
- Validate daemon start and one end-to-end speak call
