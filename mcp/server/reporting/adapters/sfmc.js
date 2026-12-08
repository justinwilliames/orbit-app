/** Salesforce Marketing Cloud: journey population and goal counts. All unverified. */
import { sfmcGet } from "../../esp/sfmc-api.js";
import { EspApiError } from "../../esp/errors.js";
import { num } from "../model.js";

const ENDPOINT = "/interaction/v1/interactions";

export async function pull({ config, program, timezone }) {
  const res = await sfmcGet({ config, endpoint: ENDPOINT, params: { id: program.id, extras: "stats" } });
  const items = Array.isArray(res?.items) ? res.items : [];
  const journey = items.find((i) => [i?.id, i?.key, i?.definitionId].map(String).includes(String(program.id)));
  if (!journey) {
    throw new EspApiError({ code: "not_found", platform: "sfmc", endpoint: ENDPOINT, detail: "No journey matches program_id." });
  }
  return {
    raw: [{
      scope: "program", channel: "all", bucket: 0,
      values: { entries: num(journey.stats?.cumulativePopulation), conversion: num(journey.stats?.metGoal) },
    }],
    requests: [`GET ${ENDPOINT}?id={id}&extras=stats`],
    warnings: [
      "Lifetime totals for the journey version returned; the period is not applied.",
      "Email sends, opens and clicks are not in this REST read. Salesforce's reference could not be read, so nothing here is verified.",
    ],
    truncated: false, name: journey.name ?? null, currency: null, timezone,
  };
}
