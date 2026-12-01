# Navigation research: Command Centre top nav

## Conclusion

Move the area switcher into a **unified title/toolbar** as a labelled **segmented control**, set the window title to the current area, and give each area a Cmd-number shortcut mirrored in the menu bar. Do not use a sidebar or an icon-only rail. Evidence below.

## Pulsar today (observed in code)

- `CommandCentreView.swift:190-238`: the nav is an in-content `HStack` holding the Pulsar mark, a "Command Centre" title with a stats line, a text segmented `Picker`, then Voice and Slack chips. It collapses through `ViewThatFits`, down to a stacked layout.
- `CommandCentreView.swift:7`: tabs are Orchestrator, Home, Needs you, Missions and "Command Centre" (plus a hidden Setup tab). The map tab shares its name with the in-content title.
- `CommandCentreView.swift:903-906`: a plain `.titled` NSWindow titled "Pulsar Command Centre", with no toolbar.
- Result: custom chrome under a default title bar. "Command Centre" appears three times; none says which area you are in.

## Apple HIG

Apple's HTML pages are JS-rendered and WebFetch returned only their titles. The text below comes from the JSON that backs each page, at `developer.apple.com/tutorials/data/design/human-interface-guidelines/<page>.json`. It covers the same pages as the URLs cited.

- **Toolbars** (https://developer.apple.com/design/human-interface-guidelines/toolbars)
  - A macOS toolbar sits "below or integrated with the title bar"; titles can sit inline with controls.
  - Give each window a useful title. Don't use the app name. Keep it under about 15 characters.
  - Leading edge: sidebar toggle, then title. Centre: common controls. Trailing edge: primary action, search, More menu.
  - Use at most about three groups. Prefer system symbols without borders.
  - "Make every toolbar item available as a command in the menu bar."
  - **Tab views** (https://developer.apple.com/design/human-interface-guidelines/tab-views)
  - For "closely related areas of content" in the main window area, with noun labels.
  - "Avoid providing more than six tabs."
  - The control can be hidden when the app switches panes programmatically.
- **Segmented controls** (https://developer.apple.com/design/human-interface-guidelines/segmented-controls)
  - "Use a tab view in the main window area, instead of a segmented control, for view switching."
  - A segmented control is for views or modes in a toolbar or inspector.
  - Keep about 5-7 segments at most. Don't mix text and images in one control. Use noun labels. Give icon segments tooltips.
- **Sidebars** (https://developer.apple.com/design/human-interface-guidelines/sidebars)
  - A sidebar "requires a large amount of vertical and horizontal space".
  - At most two levels; give it a show/hide control; don't hide it by default.
- **Windows** (https://developer.apple.com/design/human-interface-guidelines/windows)

**When each applies.** Sidebars suit many or hierarchical destinations. Tab views and segmented controls suit a few peer areas. Pulsar has five peers and no hierarchy.

**Tension to note.** HIG favours a *tab view* over a segmented control for main-area switching. Its tab view is the in-content boxed control, which is a poor fit for a full-bleed chat panel and kanban. A toolbar segmented control is the pattern the HIG itself endorses for switching views in a toolbar.

## Strong Mac apps

Visual claims (active state, density, icons vs labels, chrome blending) need screenshots, and I viewed none. They are **not verified** for every app below.

| App | Verified from a fetched page | Not verified |
|---|---|---|
| Things | Cmd-1..6 jump to Inbox, Today, Upcoming, Anytime, Someday, Logbook. Cmd-/ toggles the sidebar. Opt-Cmd-T toggles the toolbar. Shift-Cmd-O opens a navigation popover ([support article](https://culturedcode.com/things/support/articles/2785159/)). | Active-state styling, density |
| Xcode | Cmd-1..9 pick navigator tabs; Cmd-0 shows/hides the navigator. Source: a tutorial and a cheat sheet via search ([Kodeco](https://www.kodeco.com/ios/paths/foundational-tools-ios/43817071-introduction-to-xcode/01-getting-to-know-xcode/04)). Sources disagree on which key opens which tab. | Apple's own docs (the page 404'd); icon-only selector look |
| Arc | Third-party cheat sheets list Ctrl-1.. for Spaces and Cmd-Opt-arrows to cycle them, but disagree on Ctrl-Tab ([search results](https://www.hongkiat.com/blog/arc-browser-keyboard-shortcuts/)). | Official docs (404); sidebar visuals |
| Raycast | The manual describes keyboard-first navigation with no persistent nav bar: Cmd-K opens the Action Panel, and "Switch Windows" lists windows by title ([manual](https://manual.raycast.com/navigation)). | Visual density |
| Slack | Help page lists Ctrl-3 for Activity and Cmd-K for the switcher. It does not list Cmd-number workspace switching ([help](https://slack.com/help/articles/115003340723-Keyboard-shortcuts-for-Slack)). | Rail vs sidebar look |
| Linear, Notion Calendar, Craft | Nothing. The Linear and Craft shortcut pages 404'd, and Notion's help page has no calendar navigation. | **All** |

Pattern from the verified rows: Things and Xcode give each area a Cmd-number key and let you hide the nav.

## What fits Pulsar

**Recommended: Option A, a unified toolbar with a labelled segmented control.**

Five peers sit under the HIG ceilings, labels beat icons, and it reclaims the header row for content.

Layout for Option A:

- **Leading:** traffic lights, then a small Pulsar mark. No sidebar toggle is needed.
- **Window title:** the current area name, shown through the system title area. Retitle the map tab, since "Command Centre" duplicates the old window name. Candidates: "Map" or "Routing".
- **Centre:** one segmented control with text labels only: Orchestrator, Home, Needs you, Missions, Map. Put the "Needs you" count in the label, as today.
- **Trailing:** Voice toggle, Slack panel toggle with unread badge, then Settings. That is one group of at most three.
- **Stats line:** move into Home content or the speaking strip.
- **Chrome:** system toolbar background; brand colour in content and the selected-segment tint (HIG: reduce custom toolbar tint).

**Option B: slim sidebar (NavigationSplitView).** Scales past six areas, but costs sidebar width next to a chat panel and the Slack column. Only if Pulsar gains hierarchy.

**Option C: icon rail.** Densest, but the HIG prefers labelled controls and "Needs you" / "Missions" are hard to draw. Only for a compact floating panel.

**Keyboard shortcuts (proposed, not Pulsar's current behaviour).**

- Cmd-1 to Cmd-5: Orchestrator, Home, Needs you, Missions, Map.
- Option-Cmd-S: toggle Slack panel.
- Cmd-, : Settings.
- All as View-menu commands (HIG: every toolbar item also a menu command); same keys in tooltips.
