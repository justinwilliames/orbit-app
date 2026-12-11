> Personas are fictional cognitive frames — see the disclaimer at the top of the orbit-team SKILL.md. Nothing here is a statement by or about a real person.

# R1 Vector (product lens): Command Centre window, 11 Dec 2026

Written by the design lead seat from the same captures as `R1-nebula.md`; no separate agent ran. Product question: what makes the window more useful per minute of attention?

## Top findings (product)

1. **First-run comprehension beats new modules.** A new window opens at 1280 with six unnamed glyphs as its main control. Before adding any module, name the ones there. Cheapest change with the widest reach: every new install sees it.
2. **Views must mean something at every size.** Views (Default, Comms, Map focus) are the product's answer to "what am I doing now". Below 900 they all collapse to one order, so the feature silently stops working on a laptop split screen.
3. **The Agents slot should earn its place or yield it.** It is the top-left slot of Default, the first place eyes land, and it is empty until an agent speaks. Either show what is coming ("Agents speak here as they work") in one line and give the height to Missions, or move Agents down the column.

## Module ideas, ranked

1. **Pull requests module.** Open PRs from agents with CI state and a link, sourced from `MissionLinks`. High value: it is where work lands. Needs a data reader; defer to a build lane with Nova.
2. **Usage and limits module.** The layout comment already reserves a slot ("When Usage ships, append it below System Health"). Ranked second because a branch (`layout/usage-limit-event`) is in flight.
3. **Today digest.** One card: what shipped, what is waiting on you, what is stuck. Overlaps Missions; build only if Missions stays a log.

## Dissent

- I would not add a module before fixing findings 1 and 2. More modules make the unlabelled control worse.
- Counts disagree in the captures: Missions says "Needs you · 1" while the map header says "0 waiting". The Missions row is fixture work-log data and the map counts session states (`MapPresence.countLabel`), so this may be a fixture artefact. Verify on a live install before treating it as a bug.
