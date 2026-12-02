import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class LaunchRequestCardTests: XCTestCase {
    private final class State: ObservableObject {
        @Published var entries: [SessionLaunchQueueEntry]
        @Published var notices: [LaunchedSession]
        init(entries: [SessionLaunchQueueEntry], notices: [LaunchedSession]) {
            self.entries = entries; self.notices = notices
        }
    }
    private struct Harness: View {
        @ObservedObject var state: State
        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text("Needs you").font(.title2)
                LaunchRequestList(entries: state.entries, notices: state.notices, approve: { id in
                    state.entries.removeAll { $0.id == id }
                }, dismiss: { id in state.notices.removeAll { $0.requestId == id } })
                Spacer()
            }.padding(20).frame(width: 640, height: 500).background(DesignTokens.surface)
        }
    }
    private func descendants(_ object: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        return [object] + (object.accessibilityChildren?() ?? []).flatMap { descendants($0 as AnyObject, depth: depth + 1) }
    }
    private func visibleText(_ objects: [AnyObject]) -> String {
        objects.flatMap { object -> [String] in
            var text: [String] = []
            if let label = object.accessibilityLabel?() { text.append(label) }
            if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
               let string = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String {
                text.append(string)
            }
            return text
        }.joined(separator: "\n")
    }
    func testRealRequestShapeRendersParentBriefAndActionsOffscreenLightAndDark() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        // Keys and JSON types match the read-only request-directory inspection; all values are generic.
        let data = Data(#"{"account":"default","brief":"Verify the build output.\nReturn the checks here.","cwd":"/tmp/project","id":"request-build","mission":"mission-build","outward":false,"parent":"parent-session","permissionMode":"acceptEdits","requested_by":"parent-session","taskKind":"build","title":"Build verification","triage":{"independentUnits":1,"expectedContextFraction":0.1,"needsFreshWindow":false,"parallelUnits":1,"requiredReadTokens":0,"needsOpusReasoning":true,"irreducibleReadSurface":true},"worktree":false}"#.utf8)
        let request = try JSONDecoder().decode(SessionLaunchRequest.self, from: data)
        for scheme in [ColorScheme.light, .dark] {
            let state = State(entries: [.init(request: request, result: .init(status: .queued, reason: "Waiting for approval in Needs you."), parentTitle: "Orchestrator")],
                notices: [.init(requestId: "started-one", sessionId: "session-one", title: "Review output", startedAt: Date())])
            let host = NSHostingView(rootView: Harness(state: state).preferredColorScheme(scheme))
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(40))
            let objects = descendants(host)
            let labels = visibleText(objects)
            XCTAssertTrue(labels.contains("From Orchestrator"), labels)
            XCTAssertTrue(labels.contains("“Verify the build output.”"), labels)
            XCTAssertTrue(labels.contains("Started: Review output"), labels)
            XCTAssertFalse(window.isOnAnyScreen)
            if let path = ProcessInfo.processInfo.environment["PULSAR_HOTFIX_SCREENSHOTS"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("launch-cards-\(scheme == .light ? "light" : "dark").png"))
            }
            let allow = try XCTUnwrap(objects.first { $0.accessibilityLabel?() == "Allow" })
            XCTAssertTrue(allow.accessibilityPerformPress?() ?? false)
            XCTAssertTrue(state.entries.isEmpty, "Allow must visibly remove the waiting card")
            let dismiss = try XCTUnwrap(objects.first { $0.accessibilityLabel?() == "Dismiss" })
            XCTAssertTrue(dismiss.accessibilityPerformPress?() ?? false)
            XCTAssertTrue(state.notices.isEmpty, "Dismiss must visibly remove the FYI")
            state.entries = [.init(request: request, result: .init(status: .queued_cap, reason: "Rolling-hour cap reached. Pulsar will retry automatically."))]
            host.layoutSubtreeIfNeeded()
            try await SafeSleep.sleep(.milliseconds(30))
            let cappedLabels = visibleText(descendants(host))
            XCTAssertFalse(cappedLabels.contains("Allow"), cappedLabels)
        }
    }
}
