# Contributing

Thanks for helping. Pulsar (shipped as Orbit) is free and open source under the
[MIT licence](LICENSE). Anyone can fork it, change it and send a pull request.

## What you need

- A Mac on macOS 26 (Tahoe) or later. The app uses Liquid Glass APIs, so it does not
  build on older systems.
- Xcode 26 or its command line tools, for Swift and the Metal toolchain.
- Python 3 with Pillow and numpy, for the cast checks:
  `python3 -m pip install Pillow numpy`.
- No Apple Developer ID and no API keys. The build is unsigned.

## Build and test

From a clean clone:

```bash
git clone https://github.com/justinwilliames/pulsar-by-orbit.git
cd pulsar-by-orbit

cd macos/Pulsar
swift build

cd ../..
./scripts/run-tests.sh
./scripts/test-integration-parity.sh
./scripts/cast-check.sh
```

These are the same checks CI runs on pull requests from branches of this repository.

### Tests that touch real things

Most tests use fixtures. A few do not, and they are opt-in:

- **UISnapshotHarness** (`macos/Pulsar/Tests/UISnapshotHarness.swift`, run with
  `scripts/ui-snapshots.sh`) renders the real app. Treat it as able to start real
  Claude CLI processes and to use your signed-in Claude account and Pulsar's saved
  claude.ai web data. The live capture runs only when you set both
  `PULSAR_ARTIFACT_LIVE_TEST=1` and `PULSAR_ARTIFACT_LIVE_URL`. Do not run it on an
  account you care about, and never in CI.
- `scripts/test-headless-live.py`, `scripts/test-spawn-permissions.sh` and
  `scripts/test-spawn-focus.sh` are opt-in tests that run a real Claude CLI turn.
  They need you signed in and use your plan's usage.

## Pull requests

1. Fork the repo and branch from `main`.
2. Keep each pull request to one change. Say what it changes and how you tested it.
3. Run the build and the three test scripts above before you open it.
4. Do not commit secrets, `.env` files, signing keys or anything from your own
   `~/.claude` or `~/.pulsar` folders. `.gitignore` blocks the common ones.
5. Do not commit personal data: real names, emails, transcripts or screenshots of
   real sessions. Use fixtures.
6. Images of the cast must follow [design/drones/PROVENANCE.md](design/drones/PROVENANCE.md).
   No real person's likeness.

CI runs on a self-hosted runner on the maintainer's Mac (label `orbit-local`), not on
GitHub-hosted machines. Pull requests from forks do not run there: the build job only
runs for pushes, manual runs and pull requests from branches of this repository. If you
send a pull request from a fork, run the build and test scripts above yourself and say
so in the pull request; a maintainer runs CI on it from a branch here.

The runner lives in `~/actions-runner-pulsar` and runs as a per-user launchd service.
CI only runs while that Mac is awake and signed in. Check it with
`cd ~/actions-runner-pulsar && ./svc.sh status`.

## Reporting bugs and security issues

Open an issue for bugs and ideas. Report security problems privately, as set out in
[SECURITY.md](SECURITY.md).

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
