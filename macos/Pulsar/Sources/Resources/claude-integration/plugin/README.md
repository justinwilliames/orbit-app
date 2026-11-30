# Pulsar Team plugin payload

The existing add-on identifies its upstream source as the separate
`justinwilliames/pulsar-chief-of-staff` repository. Its source is not included
in this checkout; no private content or credentials are bundled here.

Before distributing, copy the upstream local marketplace content into this
directory, including `.claude-plugin/marketplace.json`, the plugin manifest,
and all referenced plugin files. Keep the marketplace and plugin names
`pulsar-chief-of-staff` to match the existing Claude CLI installer.

This README alone is not an installable plugin. The app prefers a bundled
marketplace when present; otherwise it uses only the user's explicit
`commandCentrePluginSource` in `~/.claude/command-centre.json` (an absolute
local marketplace path or accessible GitHub `owner/repo`). It rejects missing,
unreachable and HTTP 404 sources and reports a fix instead of claiming success.

SwiftPM copies the entire `claude-integration` directory; the app build script
preserves this plugin directory when refreshing the other integration files.
