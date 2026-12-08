# Privacy

Orbit is free and open source. It runs on your machine, needs no account and
no licence key, and sends nothing home. There is no telemetry, no analytics
and no Orbit server.

## What Orbit sends on its own behalf

Nothing, by default.

The one optional exception is the update check. It is off unless you tick
**Check for Orbit updates on startup** in the extension settings or set
`ORBIT_UPDATE_CHECK=1`. When on, Orbit makes one unauthenticated GET a day to
the public GitHub API
(`https://api.github.com/repos/justinwilliames/orbit-mcp/releases/latest`)
and caches the answer at `~/.orbit/version-cache.json`. It sends no
identifiers, no usage and no arguments. `orbit_check_version` makes the same
request, and only when you call it.

## Everything else Orbit talks to

Orbit's other network calls all go to a platform *you* configured, using
*your* credentials, and only when you call the tool that needs it: Braze,
Stripo, Figma, Google AI (Gemini), Iterable, Klaviyo, Mailchimp, Customer.io,
Salesforce Marketing Cloud, Segment, RudderStack, Amplitude, Databricks, and
DNS resolvers for the email authentication checks. Some audit tools fetch a
public URL you hand them, such as an unsubscribe page. Orbit is not a proxy.
No data of yours routes through any server run by Orbit's author.

## What stays on your machine

Everything Orbit makes is written locally, under `~/Orbit` and `~/.orbit`.
Credentials you enter in the extension settings stay in your app's local
configuration. The optional debug trace (`ORBIT_DEBUG_TRACE=1`) writes to
`~/Orbit/logs/orbit-trace.jsonl` and records a hash of each tool's arguments,
never the arguments themselves.

Privacy for the optional Gemini image tools is covered in
[docs/IMAGE-GENERATION-PRIVACY.md](docs/IMAGE-GENERATION-PRIVACY.md).
