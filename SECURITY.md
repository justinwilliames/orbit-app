# Security Policy

## Supported Versions

Security fixes are provided for the latest release and the latest commit on the
`main` branch.

## Reporting a Vulnerability

Please do not open public GitHub issues for security vulnerabilities.

Report vulnerabilities privately using GitHub's security reporting flow:

1. Open this repository's **Security** tab.
2. Click **Report a vulnerability**.
3. Include the details below.

If private reporting is unavailable, open a non-sensitive issue asking for a secure contact channel.

Include:

- A clear description of the issue
- Reproduction steps or a proof of concept
- Impact assessment
- Any suggested remediation

You should receive an acknowledgment within 3 business days.

## Scope

In scope:

- The Pulsar app, its local HTTP control API on `127.0.0.1:7865` and its token.
- The hooks, scripts and skills it installs into Claude Code and Codex.
- The update path: the Sparkle appcast and the signed release `.dmg`.
- The GitHub Actions workflows in this repository.

Out of scope: Claude Code, Codex, Sparkle and other third-party projects. Report
those to their owners.

## Handling secrets

This repository holds no secrets. The Sparkle EdDSA private key that signs updates
lives only in the `SPARKLE_ED_PRIVATE_KEY` Actions secret. Workflows triggered by pull
requests from forks never receive it. If you find a credential in this repository or
its history, report it privately as above.
