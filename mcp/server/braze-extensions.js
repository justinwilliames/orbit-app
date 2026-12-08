/**
 * Registration for the 0.46.0 Braze API expansion, in one place.
 *
 * server/index.js is frozen at a line ceiling pending its split
 * (CLAUDE.md, deferred refactor #1), so four new tool modules get one
 * import and one call there instead of eight lines. Each module still
 * owns its own schema, handler and tests; this file only wires them.
 *
 *   orbit_audit_braze_translations      read   braze-translations.js
 *   orbit_validate_braze_catalog_refs   read   braze-catalogs.js
 *   orbit_replace_braze_image           write  braze-media-replace.js
 *   orbit_duplicate_braze_campaign      write  braze-campaign-duplicate.js
 *
 * The two writes default to a dry run and only call Braze with
 * `confirm: true`; their annotations live in tool-annotations.js.
 */
import { registerBrazeTranslationsTools } from "./braze-translations.js";
import { registerBrazeCatalogTools } from "./braze-catalogs.js";
import { registerBrazeMediaReplaceTools } from "./braze-media-replace.js";
import { registerBrazeCampaignDuplicateTools } from "./braze-campaign-duplicate.js";

export function registerBrazeApiExpansionTools(deps) {
  registerBrazeTranslationsTools(deps);
  registerBrazeCatalogTools(deps);
  registerBrazeMediaReplaceTools(deps);
  registerBrazeCampaignDuplicateTools(deps);
}
