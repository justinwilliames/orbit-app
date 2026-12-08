# Install Orbit for Codex

This package installs the local Orbit plugin for Codex. Orbit is free and open source. It needs no account and no licence key.

## macOS or Linux

1. Extract the ZIP.
2. Open Terminal in this folder.
3. Run `bash install.sh`.
4. Restart the ChatGPT desktop app and start a new Codex task.

## Windows

1. Extract the ZIP.
2. Open PowerShell in this folder.
3. Run `./install.ps1`.
4. Restart the ChatGPT desktop app and start a new Codex task.

The installer keeps Orbit at `~/plugins/orbit` and adds it to the personal Codex marketplace. Optional platform credentials (Braze, Klaviyo and the rest) go in `~/.orbit/config.json` as `ORBIT_*` keys. Environment variables override values in that file.

To verify the install, ask Codex: **Check my Orbit setup.**

Source and any future releases: https://github.com/justinwilliames/orbit-mcp
