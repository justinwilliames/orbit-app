/** Markdown and a self-contained HTML page. No scripts, no remote assets. */
import { NOT_AVAILABLE } from "./model.js";

const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
const mdEsc = (v) => String(v ?? "").replace(/([\\|`*_[\]<>])/g, "\\$1").replace(/[\r\n]+/g, " ");
const pct = (v) => (v == null ? null : `${(v * 100).toFixed(Math.abs(v) < 0.01 ? 3 : 2)}%`);
const int = (v) => (v == null ? null : v.toLocaleString("en-US", { maximumFractionDigits: 2 }));
const short = (c) => (c?.status === "ok" || c?.status === "derived" ? int(c.value) : c?.status === "incomplete" ? "incomplete" : c?.status === "missing_in_response" ? "not returned" : "n/a");
const rateText = (r) => (r.value == null ? (r.n === 0 ? "no volume" : "n/a") : pct(r.value));

const COLS = [["send", "Send"], ["delivered", "Delivered"], ["bounce", "Bounce"], ["unique_open", "Unique open"], ["unique_click", "Unique click"], ["unsubscribe", "Unsub"], ["complaint", "Complaint"], ["conversion", "Conversion"], ["revenue", "Revenue"]];
const RATE_COLS = [["delivery_rate", "Delivery"], ["open_rate", "Open"], ["click_rate", "Click"], ["unsubscribe_rate", "Unsub"], ["conversion_rate", "Conversion"]];

/** A format-free list of tables and notes both renderers share. */
function sections(s) {
  const out = [];
  out.push({
    title: "Counts by step",
    head: ["Step", "Channel", ...COLS.map((c) => c[1]), "Currency"],
    body: s.steps.map((r) => [r.step?.name ?? r.step?.id ?? r.program.name ?? r.program.id, r.channel, ...COLS.map(([m]) => short(r.metrics[m])), r.currency ?? "unknown"]),
    note: `"n/a" means ${NOT_AVAILABLE}. "not returned" means the response left it out. Neither is zero.`,
  });
  out.push({
    title: "Rates by step",
    head: ["Step", "Channel", ...RATE_COLS.map((c) => c[1])],
    body: s.steps.map((r) => [r.step?.name ?? r.step?.id ?? r.program.name ?? r.program.id, r.channel,
      ...RATE_COLS.map(([k]) => `${rateText(r.rates[k])}${r.rates[k].value == null ? "" : ` (${int(r.rates[k].x)} of ${int(r.rates[k].n)} ${r.rates[k].denominator})`}`)]),
    note: "Each rate shows its count and its denominator.",
    bars: s.steps.filter((r) => r.rates.click_rate.value != null).map((r) => ({ label: r.step?.name ?? r.step?.id ?? r.program.id, value: r.rates.click_rate.value, text: rateText(r.rates.click_rate) })),
    barsTitle: "Click rate by step",
  });
  if (s.history) {
    out.push({
      title: "Against the step's own history",
      head: ["Step", "Rate", "This period", "Earlier", "Usual range (95%)", "Adjusted p", "Reading"],
      body: s.history.results.map((r) => r.status === "tested"
        ? [r.step_label, r.rate, pct(r.current_rate), pct(r.history_rate), `${pct(r.usual_range_95.low)} to ${pct(r.usual_range_95.high)}`, r.p_adjusted.toFixed(4), r.verdict]
        : [r.step_label, r.rate, "", "", "", "", `${r.status.replaceAll("_", " ")}: ${r.reason}`]),
      note: `${s.history.method}. ${s.history.reading}`,
    });
  }
  const flagged = s.deliverability.results.filter((r) => ["watch", "breach", "severe"].includes(r.status));
  out.push({
    title: "Deliverability watch",
    head: ["Step", "Rate", "Value", "95% interval", "Threshold", "Status"],
    body: s.deliverability.results.filter((r) => r.rate !== "delivery_rate").map((r) => [r.step_label, r.rate, rateText(r), r.interval_95 ? `${pct(r.interval_95.low)} to ${pct(r.interval_95.high)}` : "", r.threshold == null ? "" : pct(r.threshold), r.status.replaceAll("_", " ")]),
    note: `${flagged.length} flagged. ${s.deliverability.threshold_source} ${s.deliverability.caution}`,
  });
  out.push({
    title: "Channel mix",
    head: ["Channel", "Send", "Share of send", "Conversion", "Revenue"],
    body: s.channel_mix.channels.map((c) => [c.channel, int(c.metrics.send.value) ?? "withheld", pct(c.metrics.send.share) ?? "withheld", int(c.metrics.conversion.value) ?? "withheld", int(c.metrics.revenue.value) ?? "withheld"]),
    note: `"withheld" means at least one step has no value, so a total would be too low. ${s.channel_mix.reading}`,
  });
  return out;
}

function headline(s) {
  const p = s.period;
  return `${p.start} to ${p.end}, ${p.timezone}, ${p.basis === "lifetime" ? "lifetime totals" : "events in the period"}`;
}

function provenanceRows(s) {
  return s.provenance.map((p) => [p.source, p.endpoint ?? "supplied rows", p.pulled_at ?? "unknown", p.doc_verified ?? "not applicable", p.doc_url ?? ""]);
}

function definitionRows(s) {
  return s.provenance.flatMap((p) => Object.entries(p.definitions ?? {}).map(([m, d]) => [p.source, m, d.field ?? "n/a", d.definition, d.verified ? "yes" : "no"]));
}

export function toMarkdown(s) {
  const table = (head, body) => [`| ${head.map(mdEsc).join(" | ")} |`, `|${head.map(() => "---").join("|")}|`, ...body.map((r) => `| ${r.map(mdEsc).join(" | ")} |`)].join("\n");
  const parts = [`# ${mdEsc(s.title)}`, headline(s), s.causality];
  if (s.truncated) parts.push("**The read was cut short, so totals are incomplete.**");
  for (const x of sections(s)) parts.push(`## ${x.title}`, x.body.length ? table(x.head, x.body) : "No rows.", x.note);
  parts.push("## Source", table(["Source", "Endpoint", "Pulled at", "Doc verified", "Documentation"], provenanceRows(s)));
  if (definitionRows(s).length) parts.push("## Definitions", table(["Source", "Metric", "Field", "Definition", "Verified"], definitionRows(s)));
  if (s.warnings.length) parts.push("## Notes", s.warnings.map((w) => `- ${mdEsc(w)}`).join("\n"));
  return `${parts.join("\n\n")}\n`;
}

function bars(list, title) {
  if (!list?.length) return "";
  const max = Math.max(...list.map((b) => b.value)) || 1;
  const h = list.length * 30 + 4;
  const rows = list.map((b, i) => {
    const y = i * 30 + 4;
    return `<text x="0" y="${y + 15}">${esc(String(b.label).slice(0, 26))}</text><rect x="190" y="${y}" width="${Math.max(1, (b.value / max) * 340).toFixed(1)}" height="20" rx="3"/><text x="${(196 + (b.value / max) * 340).toFixed(1)}" y="${y + 15}">${esc(b.text)}</text>`;
  }).join("");
  return `<figure><figcaption>${esc(title)}</figcaption><svg viewBox="0 0 620 ${h}" role="img" aria-label="${esc(title)}: ${esc(list.map((b) => `${b.label} ${b.text}`).join(", "))}">${rows}</svg></figure>`;
}

export function toHtml(s) {
  const table = (head, body) => `<div class="scroll"><table><thead><tr>${head.map((h) => `<th scope="col">${esc(h)}</th>`).join("")}</tr></thead><tbody>${body.map((r) => `<tr>${r.map((c, i) => (i === 0 ? `<th scope="row">${esc(c)}</th>` : `<td>${esc(c)}</td>`)).join("")}</tr>`).join("")}</tbody></table></div>`;
  const body = sections(s).map((x) => `<section><h2>${esc(x.title)}</h2>${bars(x.bars, x.barsTitle)}${x.body.length ? table(x.head, x.body) : "<p>No rows.</p>"}<p class="note">${esc(x.note)}</p></section>`).join("");
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>${esc(s.title)}</title><style>
:root{--bg:#fbfbf9;--fg:#1b1f23;--mute:#59616a;--line:#d9dcdf;--bar:#2f6f8f;color-scheme:light dark}
@media (prefers-color-scheme:dark){:root{--bg:#15181b;--fg:#e9ebed;--mute:#a3abb3;--line:#353b41;--bar:#69b1d3}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.5 system-ui,sans-serif}
main{max-width:1180px;margin:0 auto;padding:32px 16px 64px}h1{font-size:28px;line-height:1.2;margin:0 0 8px}h2{font-size:19px;margin:40px 0 12px}
p{max-width:75ch}.lead,.note{color:var(--mute)}.note{font-size:14px}.alert{border-left:4px solid #b3541e;padding-left:12px}
.scroll{overflow-x:auto}table{border-collapse:collapse;width:100%;font-size:14px;font-variant-numeric:tabular-nums}
th,td{text-align:left;padding:8px 14px 8px 0;border-bottom:1px solid var(--line);vertical-align:top}thead th{color:var(--mute);font-weight:600;white-space:nowrap}
tbody th{font-weight:600;min-width:120px}figure{margin:0 0 16px}figcaption{font-size:14px;color:var(--mute);margin-bottom:6px}
svg{width:100%;max-width:700px;height:auto}svg text{font-size:13px;fill:var(--fg)}svg rect{fill:var(--bar)}li{max-width:75ch}
</style></head><body><main><h1>${esc(s.title)}</h1><p class="lead">${esc(headline(s))}</p><p>${esc(s.causality)}</p>
${s.truncated ? '<p class="alert">The read was cut short, so totals are incomplete.</p>' : ""}
${body}
<section><h2>Source</h2>${table(["Source", "Endpoint", "Pulled at", "Doc verified", "Documentation"], provenanceRows(s))}</section>
${definitionRows(s).length ? `<section><h2>Definitions</h2>${table(["Source", "Metric", "Field", "Definition", "Verified"], definitionRows(s))}</section>` : ""}
${s.warnings.length ? `<section><h2>Notes</h2><ul>${s.warnings.map((w) => `<li>${esc(w)}</li>`).join("")}</ul></section>` : ""}
</main></body></html>
`;
}
