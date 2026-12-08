# About Pulsar

Pulsar is a free, open source macOS menu-bar companion for Claude Code (and Codex). It is made by Orbit and released under the MIT licence.

Pulsar used to have a page on the Orbit website. The website has been retired, and this repository is now the home of the app. This page keeps the parts of that page that are still true.

## Watch your whole agent fleet work

When Claude Code fans work out to sub-agents, Pulsar shows them as characters in your menu bar. One searches the code, another reviews it, a third builds. That work is usually invisible. Pulsar surfaces it: each sub-agent appears while it works and goes away when it is done.

The current cast and what each character covers is in [Meet the cast](../README.md#meet-the-cast) in the README. The characters are fictional lenses for agent work, not real people.

## It tells you when to look back

Long tasks mean staring at a terminal that is not done yet. Pulsar speaks the moment one finishes, so you can step away. Speech is generated on your Mac. There is no speech account, no API key, and no cloud synthesis. A fresh line is composed each turn rather than a canned one. See [PRIVACY.md](PRIVACY.md) for exactly what leaves your machine.

## Every session, on one board

Turn on Missions and your Claude Code work shows up in one place, with a flag when something needs you back. How Missions gets its data is described in [work-log.md](work-log.md). The Command Centre window that holds all of this is described in the README under [Command Centre](../README.md#command-centre).

## How it works

Pulsar wires into Claude Code with one click: it installs its own skill and hooks for you, merging with what you already have and backing up your settings first. When agents spawn, their characters appear. When a task finishes, Pulsar speaks. What is on screen matches what is actually running.

## What it needs

An Apple Silicon Mac on macOS 26 (Tahoe) or later, and Claude Code, Codex, or both. See [Requirements](../README.md#requirements).

## Get it

Download the latest DMG from [Releases](https://github.com/justinwilliames/pulsar-by-orbit/releases/latest). Setup steps are in the README under [Install the app](../README.md#install-the-app). Mac-specific setup notes are in [SETUP_MAC.md](SETUP_MAC.md).

## Related

[Orbit MCP](https://github.com/justinwilliames/orbit-mcp) gives Claude the Orbit lifecycle-marketing toolkit. It is a separate project.
