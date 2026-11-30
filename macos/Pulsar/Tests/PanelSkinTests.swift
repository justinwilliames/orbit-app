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
        const logs = [];
        const console = {log: value => logs.push(value)};
        const report = value => {};
        function element(position, box, options = {}) {
            const values = {visibility: options.visibility || ''}, priorities = {};
            return {position, options, children: [],
                style: {getPropertyValue: k => values[k] || '', getPropertyPriority: k => priorities[k] || '',
                    setProperty: (k, v, p) => { values[k] = v; priorities[k] = p; }, removeProperty: k => { delete values[k]; }},
                getBoundingClientRect: () => box,
                closest: selector => selector === '.p-tab_rail' ? options.rail : options.popup,
                querySelector: selector => options.popupChild || null,
                contains: other => options.ancestor ? other === composer : false};
        }
        const composer = element('relative', rect(0, 300, 600, 80));
        const overlap = element('fixed', rect(20, 320, 40, 40), {visibility: 'visible'});
        const absolute = element('absolute', rect(480, 330, 30, 30));
        const pinned = element('fixed', rect(10, 390, 40, 10));
        const rail = element('absolute', rect(10, 10, 40, 40), {rail: true});
        const popup = element('fixed', rect(20, 320, 100, 50), {popup: true});
        const menuAncestor = element('absolute', rect(20, 320, 100, 50), {popupChild: true});
        const composerAncestor = element('fixed', rect(0, 0, 600, 400), {ancestor: true});
        const composerChild = element('absolute', rect(20, 320, 20, 20));
        composer.contains = el => el === composerChild;
        const normal = element('relative', rect(200, 320, 30, 30));
        const separate = element('fixed', rect(400, 40, 30, 30));
        const elements = [composer, overlap, absolute, pinned, rail, popup, menuAncestor, composerAncestor, composerChild, normal, separate];
        const document = {
            querySelector: selector => selector.includes('textbox') ? composer : {getBoundingClientRect: () => rect(0, 0, 600, 400)},
            querySelectorAll: selector => elements
        };
        const getComputedStyle = el => ({position: el.position});
        """)
        context.evaluateScript(probe + "\nhideOverlappingControls();")
        for name in ["overlap", "absolute", "pinned", "rail"] {
            XCTAssertEqual(context.evaluateScript("\(name).style.getPropertyValue('visibility')")?.toString(), "hidden", name)
        }
        for name in ["composer", "popup", "menuAncestor", "composerAncestor", "composerChild", "normal", "separate"] {
            XCTAssertEqual(context.evaluateScript("\(name).style.getPropertyValue('visibility')")?.toString(), "", name)
        }
        XCTAssertEqual(context.evaluateScript("logs[0]")?.toString(), "[Pulsar] slack hid 2 overlapping controls")
        context.evaluateScript("restoreControls();")
        XCTAssertEqual(context.evaluateScript("overlap.style.getPropertyValue('visibility')")?.toString(), "visible")
        XCTAssertEqual(context.evaluateScript("absolute.style.getPropertyValue('visibility')")?.toString(), "")
    }
}
