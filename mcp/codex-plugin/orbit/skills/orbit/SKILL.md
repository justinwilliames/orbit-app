---
name: orbit
description: Use Orbit for lifecycle marketing, CRM, email production, email QA, deliverability, segmentation, experimentation, lifecycle programme design, or connected ESP work in Codex.
---

# Orbit for Codex

Use Orbit's MCP tools before relying on generic lifecycle-marketing reasoning.

1. At the start of an Orbit task, call `orbit_check_setup` to see which platform credentials are configured.
2. Call `orbit_route_task` with the user's request. Use `orbit_list_skills` when the user wants to browse the library.
3. Call `orbit_load_skill` for the best matching workflow and follow the returned protocol. Explicit user instructions remain authoritative.
4. Use `orbit_compose_sequence` when the work spans several Orbit workflows.
5. Before calling a tool that writes to an ESP or another third-party system, describe the concrete change when the user has not already authorized it.
6. Use `orbit_render_gate` before calling an email ready to ship. A source-only check is not a render verdict.

Orbit is ESP-agnostic. Ask what platform the user uses or call `orbit_esp_capabilities`; do not assume Braze or Stripo.

Orbit's local configuration is stored at `~/.orbit/config.json`. Environment variables override values in that file. Never print secrets or include them in a response.
