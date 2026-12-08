# Drone toolkits and connectors

A toolkit gives one drone the skills and tools for its kind of work. Iris, the Growth and Lifecycle drone, has the first one: the Lifecycle toolkit. Adding a toolkit or a connector is a data change. No Swift or UI code is needed.

## The parts

- **The engine** is Orbit's local tools server, in `mcp/`. It came from the orbit-mcp repo as a git subtree. The app bundles it with its own copy of Node in `Contents/Resources/engine`, so it runs on a Mac with nothing else installed. `scripts/stage-mcp-engine.sh` does the bundling.
- **The proxy**, `claude-integration/toolkits/toolkit-proxy.mjs`, starts the engine for one toolkit. It reads that toolkit's connector values from the Keychain and passes them to the engine as environment variables. It shows the drone only the tools on the toolkit's allow-list and refuses any other tool. It removes any saved key from the engine's replies and log lines.
- **Toolkits** are declared in `claude-integration/toolkits/toolkits.json`. One entry per drone toolkit.
- **Connectors** are declared in `claude-integration/toolkits/connectors.json`. Each one becomes a row in Settings, Providers, Connectors.
- **Skill packs** are in `claude-integration/toolkits/packs/<drone>/`. `skill-map.json` assigns every engine skill to exactly one drone, or to the shared pack with a reason. A drone's pack holds only its own skills and the shared ones.

When the user runs Set up Claude Code, the app registers each toolkit with Claude Code (`claude mcp add --scope user <server>`). It does the same with Codex when Codex is installed. Remove Orbit unregisters them. The registration holds no keys.

## Add a toolkit for another drone

1. Map the drone's skills in `skill-map.json`. Set `"drone"` on each skill that belongs to it.
2. Add an entry to `toolkits.json`:
   - `id`: a short name, such as `warehouse`.
   - `title`: the name people see, such as `Warehouse`.
   - `drone`: the drone's key in `cast.json`.
   - `pack`: the folder name under `packs/`, normally the drone's key.
   - `server`: the name Claude Code shows, such as `orbit-warehouse`. Use lower case letters, digits and hyphens.
   - `connectors`: the ids of the connectors whose values this toolkit's engine needs.
   - `tools`: the engine tools the drone may call. `python3 scripts/build-toolkit-packs.py --tools` lists the tools that the pack's skills name. Add each connector's check tool too.
   - `briefLine`: the sentence added to the drone's brief. `{pack}` becomes the pack folder and `{server}` becomes the server name.
3. Run `python3 scripts/build-toolkit-packs.py` to write the pack.
4. Run `python3 scripts/test-toolkits.py` and `./scripts/test-toolkits-swift.sh`.

The drone's brief picks up the line through `cast-data.py`. Drones without a toolkit get no line. A drone that needs another drone's toolkit for one task gets that toolkit's line in its brief from the spawner. The `pulsar-spawn` skill says when.

## Add a connector

Add an entry to `connectors.json`:

- `id`, `name`: the service, such as `braze` and `Braze`.
- `drones`: the drones whose work uses it. This is shown to people, not enforced.
- `fields`: one per value. Each has a `key`, a `label`, the `env` variable the engine reads, `secret` (masked in Settings) and `required`.
- `test`: the engine tool that checks the connection, with its `arguments`. Use `null` when there is no check.

Then add the connector's id to each toolkit that needs it. The row appears in Settings with no other change. For an engine service, the fields must match `mcp/server/integrations.js`; the tests check this.

## Secrets

- Values are stored only in the macOS Keychain. The service is `Orbit Connectors` and the account is `<connector>.<field>`.
- The app saves, checks and deletes them. It never reads a value back. Values reach `security` on standard input, never on a command line.
- The proxy reads them when the engine starts and passes them as environment variables. They are never written to a file, settings, logs or chat.
- Tests use an in-memory key store and a fake `security` tool. They never touch the real Keychain or a live service.

## Ideas for later toolkits

These are ideas only. Nothing here is built, and none of these services is known to work with the engine yet.

- Voyager: read-only BigQuery, Hex or PostHog.
- Atlas: GitHub.
- Echo: Notion pages or Slack drafts.
