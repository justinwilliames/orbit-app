import AppKit
import JavaScriptCore
import XCTest
@testable import Pulsar

final class PanelSkinTests: XCTestCase {
    func testAppearanceOverrideMapping() {
        XCTAssertEqual(AppearanceOverride(rawValue: "light")?.appearance?.name, .aqua)
        XCTAssertEqual(AppearanceOverride(rawValue: "dark")?.appearance?.name, .darkAqua)
        XCTAssertEqual(AppearanceOverride(rawValue: "system"), .system)
        XCTAssertNil(AppearanceOverride.system.appearance)
        XCTAssertNil(AppearanceOverride(rawValue: "invalid"))
    }

    func testVariablesPreserveTokenValues() {
        XCTAssertEqual(PanelSkin.cssVariables([("surface", "#fff"), ("radius", "8px")]),
                       "--pulsar-surface: #fff;\n--pulsar-radius: 8px;")
    }

    func testBothTokenModes() {
        let light = PanelSkin.tokenVariables(mode: .light)
        let dark = PanelSkin.tokenVariables(mode: .dark)
        XCTAssertTrue(light.contains("--pulsar-surface: rgba(255, 255, 255, 1.000)"))
        XCTAssertTrue(dark.contains("--pulsar-surface: rgba(10, 10, 11, 1.000)"))
        XCTAssertTrue(light.contains("--pulsar-border: rgba(0, 0, 0, 0.100)"))
        XCTAssertTrue(dark.contains("--pulsar-border: rgba(255, 255, 255, 0.100)"))
        XCTAssertTrue(light.contains("--pulsar-radius: 8px"))
        XCTAssertNotEqual(light, dark)
    }

    func testFallbackContainsOnlyBaseStyles() {
        for panel in [PanelSkin.Panel.slack, .claude] {
            let base = PanelSkin.stylesheet(panel: panel, probesPassed: false)
            XCTAssertTrue(base.contains("prefers-color-scheme: dark"))
            XCTAssertTrue(base.contains("system-ui"))
            XCTAssertTrue(base.contains("::-webkit-scrollbar"))
            XCTAssertFalse(base.contains("display: none"))
            XCTAssertFalse(base.contains("position: fixed"))
            XCTAssertFalse(base.contains("data-pulsar-chrome"))
            XCTAssertTrue(base.contains("html[data-pulsar-panel=\"\(panel.rawValue)\"]"))
            XCTAssertTrue(PanelSkin.stylesheet(panel: panel, probesPassed: true).contains("border-radius: var(--pulsar-radius)"))
        }
    }

    func testCompactStateMatrix() {
        for width: CGFloat in [320, 699, 700, 1000] {
            for overlay in [false, true] {
                for event in [PanelSkin.Event.none, .toggle, .navigation, .escape] {
                    let actual = PanelSkin.compactPane(width: width, overlayOpen: overlay, event: event)
                    if width >= 700 { XCTAssertEqual(actual, .stock) }
                    else {
                        switch event {
                        case .none: XCTAssertEqual(actual, overlay ? .sidebar : .conversation)
                        case .toggle: XCTAssertEqual(actual, overlay ? .conversation : .sidebar)
                        case .navigation, .escape: XCTAssertEqual(actual, .conversation)
                        }
                    }
                    XCTAssertEqual(PanelSkin.compactPane(width: width, overlayOpen: overlay, event: event, enabled: false), .stock)
                    XCTAssertEqual(PanelSkin.compactPane(width: width, overlayOpen: overlay, event: event, degraded: true), .stock)
                }
            }
        }
    }

    func testConversationNavigationRequiresSlackClientRoute() {
        XCTAssertEqual(PanelSkin.conversationID(URL(string: "https://app.slack.com/client/T1/C2")), "T1/C2")
        XCTAssertEqual(PanelSkin.conversationID(URL(string: "https://app.slack.com/client/T1/D2?x=1")), "T1/D2")
        XCTAssertNil(PanelSkin.conversationID(URL(string: "https://app.slack.com/client/T1")))
        XCTAssertNil(PanelSkin.conversationID(URL(string: "https://example.com/client/T1/C2")))
        XCTAssertNil(PanelSkin.conversationID(URL(string: "https://app.slack.com/client/T1/threads")))
        XCTAssertNil(PanelSkin.conversationID(nil))
    }

    func testProbeIsConfigurableAndMainRulesAreGated() {
        let script = PanelSkin.script(panel: .slack, enabled: true, pane: .conversation, probes: ["#fixture"])
        XCTAssertTrue(script.contains("const probes = [\"#fixture\"]"))
        XCTAssertTrue(script.contains("!probes.every"))
        XCTAssertTrue(script.contains("skinDegraded: degraded"))
        XCTAssertTrue(script.contains("degraded ? safeCSS : siteCSS"))
    }
}

extension PanelSkinTests {
    // Lets CI or a developer syntax-check the injected script with `node --check`.
    func testScriptCanBeDumped() throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_DUMP_SKIN_JS"] else { return }
        for panel in [PanelSkin.Panel.slack, .claude] {
            try PanelSkin.script(panel: panel, enabled: true, pane: .sidebar)
                .write(toFile: path + "-\(panel.rawValue).js", atomically: true, encoding: .utf8)
        }
    }
}

extension PanelSkinTests {
    func testSlackOverlapProbeHidesStructuralControlsAndPreservesComposerAndPopups() throws {
        let script = PanelSkin.script(panel: .slack, enabled: true, pane: .conversation)
        let start = try XCTUnwrap(script.range(of: "const hiddenControls = new Map();"))
        let end = try XCTUnwrap(script.range(of: "const apply = () => {"))
        let probe = String(script[start.lowerBound..<end.lowerBound])
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "JavaScript exception") }
        context.evaluateScript("""
        const rect = (left, top, width, height) => ({left, top, width, height, right: left + width, bottom: top + height});
        const logs = []; const console = {log: v => logs.push(v)}; const report = v => {};
        function node(position, box, opts = {}) {
            const values = {}, pr = {};
            return {position, box, parentElement: opts.parent || null, popup: !!opts.popup, rail: !!opts.rail,
                style: {getPropertyValue: k => values[k] || '', getPropertyPriority: k => pr[k] || '',
                    setProperty: (k, v, p) => { values[k] = v; pr[k] = p; }, removeProperty: k => { delete values[k]; }},
                getBoundingClientRect: () => box,
                closest(sel) { for (let e = this; e; e = e.parentElement) { if (sel.includes('dialog') && e.popup) return e; if (sel.includes('p-message_pane_input') && e === area) return e; } return null; },
                contains(o) { for (let e = o; e; e = e.parentElement) if (e === this) return true; return false; }};
        }
        const body = node('static', rect(0, 0, 800, 600));
        const area = node('relative', rect(0, 300, 600, 80), {parent: body});
        const composer = node('relative', rect(10, 310, 580, 60), {parent: area});
        const container = node('absolute', rect(0, 330, 60, 60), {parent: body});
        const avatar = node('static', rect(5, 335, 40, 40), {parent: container});
        const popup = node('fixed', rect(500, 300, 100, 40), {popup: true, parent: body});
        const rail = node('absolute', rect(0, 0, 70, 600), {rail: true, parent: body});
        const stack = [composer, avatar, popup];
        const inside = (b, x, y) => x >= b.left && x <= b.right && y >= b.top && y <= b.bottom;
        const document = { body,
            querySelector: sel => sel.includes('textbox') ? composer : {getBoundingClientRect: () => rect(0, 0, 800, 600)},
            querySelectorAll: sel => sel === '.p-tab_rail' ? [rail] : [],
            elementFromPoint: (x, y) => { for (let i = stack.length - 1; i >= 0; i--) if (inside(stack[i].box, x, y)) return stack[i]; return area; } };
        const getComputedStyle = el => ({position: el.position});
        """)
        context.evaluateScript(probe + "\nhideOverlappingControls();")
        for name in ["container", "rail"] {
            XCTAssertEqual(context.evaluateScript("\(name).style.getPropertyValue('visibility')")?.toString(), "hidden", name)
        }
        for name in ["composer", "popup", "area", "avatar"] {
            XCTAssertEqual(context.evaluateScript("\(name).style.getPropertyValue('visibility')")?.toString(), "", name)
        }
        XCTAssertEqual(context.evaluateScript("logs[0]")?.toString(), "[Pulsar] slack hid 1 overlapping controls")
        context.evaluateScript("restoreControls();")
        XCTAssertEqual(context.evaluateScript("container.style.getPropertyValue('visibility')")?.toString(), "")
    }
}
