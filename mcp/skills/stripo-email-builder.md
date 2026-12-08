---
name: stripo-email-builder
description: >
  Use this skill whenever the user wants to write, draft, build, scope, or design an
  email program authored in Stripo and sent through an ESP: a single email or a
  multi-email series. It produces a build spec with a purpose, audience, module list
  and slot copy per email, then covers composing, verifying, exporting and replacing
  the emails. Trigger on "write me an email", "build an email", "draft an email",
  "email build spec", "Stripo email", "Braze campaign email", "lifecycle email",
  "Canvas email", "onboarding email", "winback email", "nurture email", "activation
  email", "re-engagement email", "build spec for the X program", "build the templates",
  "push to Stripo", "export to Braze", "regenerate the emails", "the emails are
  rendering with placeholders".
---

# Stripo Email Builder

Plan an email in Stripo modules, build it, check the rendered result and export it.
This skill covers structure and process. The project's own voice guide covers words.

## 1. Gather inputs

- The goal, audience, trigger and exit for each email.
- The project's voice guide and brand kit, when they exist.
- The list of approved destination URLs.
- The current modules: run `orbit_sync_stripo_modules`, then `orbit_list_stripo_modules`.
  Module IDs change when a module is saved again, so reference modules by name and
  sync at the start of each session.
- The bindings of each module you plan to use: `orbit_inspect_stripo_module_bindings`.

## 2. Write the build spec

One section per email:

| Field | Value |
|---|---|
| When | Trigger and delay |
| Audience | Filters that apply to this email |
| Subject | Subject line |
| Preheader | Preheader |
| Modules | Ordered module names |
| CTA | Destination URL with the project's UTM convention |

Under it, list each module's slots and their final copy. Choose modules from the
user's own library to suit the email's job. Typical shapes:

| Job | Shape |
|---|---|
| Welcome | Header, hero, text with CTA, footer |
| Reminder | Header, text with CTA, footer |
| Comparison | Header, comparison table, text with CTA, footer |
| Transactional | Header, details, footer |

For a multi-email program, put the index and shared rules first: personalisation
fallbacks, tier or region filters, frequency caps, conflicts with other programs and
how the result will be measured.

## 3. Compose and verify

1. Check access with `orbit_check_stripo_auth`.
2. Call `orbit_compose_stripo_email` with the full `module_sequence` and every slot
   value. `push:false` previews show module defaults; `push:true` injects slot values.
3. Read the result with `orbit_get_stripo_email`. Check for real copy and images. Any
   placeholder text means a slot was not populated.
4. Run `orbit_render_gate` and check the byte size.

Always send the complete payload. A partial payload on a later push leaves the
omitted modules on their default copy.

Links inside a text slot should inherit the surrounding font:
`style="font-size:inherit;font-family:inherit;line-height:inherit;text-decoration:underline;"`.

## 4. Change an existing email

Reconstruct the full block order from the rendered HTML before recomposing. A block
authored directly in the editor may have no library module, and recomposing would
drop it. When every block maps to a module, recompose the whole email and export it.
When one does not, make the edit in the editor instead.

## 5. Export

- Braze: `orbit_export_stripo_email_to_braze`. Run `dry_run:true` first. Prefer an
  explicit `braze_template_map` so an existing template is updated in place.
- Other platforms: `orbit_export_stripo_email_to_esp`. Read the returned publish
  status; some platforms store a draft that still has to be published.
- To overwrite a Braze template from a local file, use `orbit_sync_to_braze` with the
  existing template ID, then read it back with `orbit_fetch_braze_template`.

If an email is too large, remove a module and recompose. Do not edit the exported HTML.

## 6. Before handoff

- [ ] Modules synced this session
- [ ] Every slot populated and read back
- [ ] CTA URLs approved and tagged
- [ ] Personalisation fallbacks tested with an empty profile
- [ ] Unsubscribe and postal address present where required
- [ ] Rendered on desktop and mobile, light and dark
- [ ] Entry, exit and suppression rules reviewed by the program owner

## Workspace management

Listing is available through `orbit_list_stripo_emails` and
`orbit_list_stripo_folders`. Deleting with `orbit_delete_stripo_email` is permanent:
show the list and get the user's confirmation first. Moving between folders happens
in the Stripo interface. See `stripo-library-cleanup`.
