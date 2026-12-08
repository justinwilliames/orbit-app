import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class WorkLogTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-01-05T09:30:00Z")!
    private var repo: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url
    }
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("work-log-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func stamp(_ minutesAgo: Double) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
    }
    private func row(_ id: String, _ state: String, title: String? = nil, line: String = "Checking the sample notes.",
                     ago: Double = 5, extra: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "title": title ?? "Sample " + id, "state": state, "line": line, "updatedAt": stamp(ago)].merging(extra) { $1 }
    }
    private func document(_ rows: [Any], curatedAgo: Double = 3, key: String = "version") throws -> Data {
        try JSONSerialization.data(withJSONObject: [key: 1, "curatedAt": stamp(curatedAgo), "rows": rows])
    }
    private func write(_ data: Data, _ store: WorkLogStore) throws {
        try FileManager.default.createDirectory(at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: store.file, options: .atomic)
    }
    private func store(_ data: Data? = nil) throws -> WorkLogStore {
        let store = WorkLogStore(home: try home())
        if let data { try write(data, store) }
        store.reload()
        return store
    }
    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() && Date() < deadline { try await SafeSleep.sleep(.milliseconds(25)) }
        XCTAssertTrue(condition(), what)
    }
    private func full() throws -> Data {
        try document([
            row("palette", "needs_you", title: "Sample palette", line: "Two options are ready.", ago: 10, extra: ["needs": "Choose ocean or forest."]),
            row("release", "needs_you", title: "Notebook release", line: "Everything else is finished.", ago: 22, extra: ["needs": "Say yes to publish the sample notebook."]),
            row("export", "working", title: "Notebook export", line: "Building the archive step.", ago: 4, extra: ["link": "https://example.com/export"]),
            row("filters", "working", title: "Search filters for the reading list and the garden planner",
                line: "Checking that a long status line wraps onto more lines and stays readable in the narrowest module.", ago: 31),
            row("calendar", "waiting", title: "Calendar sync", line: "Waiting for the calendar team.", ago: 130),
            row("notes", "done", title: "Reading notes", line: "Sorted and checked.", ago: 180)
        ])
    }

    // MARK: Reading

    func testEveryStateReadsIntoItsGroup() throws {
        let log = try WorkLog.decode(full())
        XCTAssertEqual(WorkLogRow.State.allCases.map(\.heading), ["Needs you", "Working", "Waiting on others", "Done today"])
        XCTAssertEqual(WorkLogRow.State.allCases.map { log.rows($0, now: now).map(\.id) },
                       [["palette", "release"], ["export", "filters"], ["calendar"], ["notes"]])
        XCTAssertEqual(log.rows.first?.needs, "Choose ocean or forest.")
        XCTAssertEqual(log.skipped, 0)
        XCTAssertEqual(Set(WorkLogRow.State.allCases.map(\.symbol)).count, 4, "Never colour alone")
    }

    func testOnlyFinishedRowsShowsNothingInProgress() async throws {
        let store = try store(document([row("notes", "done", title: "Reading notes")]))
        let (_, host) = try mount(WorkLogView(store: store, fixedNow: now), width: 360)
        try await settle(host)
        let text = labels(host)
        XCTAssertTrue(text.contains("Nothing in progress"), text); XCTAssertFalse(text.contains("Reading notes"), text)
    }

    func testARowWithNothingNeededIsNotWaitingOnTheUser() async throws {
        for needs in [nil, "", "  \n "] as [String?] {
            let store = try store(document([row("export", "needs_you", title: "Notebook export", extra: needs.map { ["needs": $0] } ?? [:])]))
            let log = try XCTUnwrap(store.log)
            XCTAssertTrue(log.rows(.needsYou, now: now).isEmpty)
            XCTAssertEqual(log.rows(.waiting, now: now).map(\.id), ["export"], "Still listed"); XCTAssertEqual(log.skipped, 0)
            let (_, host) = try mount(WorkLogView(store: store, fixedNow: now), width: 360)
            try await settle(host)
            XCTAssertFalse(labels(host).contains("Needs you"))
        }
    }

    func testTheReviewAndSendLineIsGone() throws {
        let sources = repo.appendingPathComponent("macos/Pulsar/Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("Ready in Orchestrator") || text.contains("review and send"), file.lastPathComponent)
        }
    }

    /// A change is on screen well inside ten seconds, both ways a file can be written.
    func testAChangeReachesTheListInsideTenSeconds() async throws {
        let store = try store(document([row("first", "working", title: "First piece")]))
        let (_, host) = try mount(WorkLogView(store: store, fixedNow: now), width: 360)
        try await settle(host)
        for (index, atomic) in [true, false, true].enumerated() {
            let title = "Rewritten piece \(index)", started = Date()
            try document([row("r\(index)", "working", title: title)]).write(to: store.file, options: atomic ? .atomic : [])
            while !labels(host).contains(title), Date().timeIntervalSince(started) < 10 { try await SafeSleep.sleep(.milliseconds(50)); host.layoutSubtreeIfNeeded() }
            XCTAssertTrue(labels(host).contains(title)); XCTAssertLessThan(Date().timeIntervalSince(started), 10)
            print("work log change on screen after \(Date().timeIntervalSince(started)) s")
        }
    }

    func testVersionAndSchemaKeysAndExtraKeys() throws {
        XCTAssertEqual(try WorkLog.decode(document([row("one", "working")], key: "schema")).rows.count, 1)
        let extra: [String: Any] = ["version": 1, "curatedBy": "Orchestrator", "nextBy": stamp(-27), "curatedAt": stamp(3), "rows": []]
        XCTAssertEqual(try WorkLog.decode(JSONSerialization.data(withJSONObject: extra)).rows, [])
        for bad: [String: Any] in [["version": 2, "curatedAt": stamp(3), "rows": []], ["curatedAt": stamp(3), "rows": []],
                                   ["version": 1, "rows": []], ["version": 1, "curatedAt": stamp(3)], ["version": 1, "curatedAt": stamp(3), "rows": "none"]] {
            XCTAssertThrowsError(try WorkLog.decode(JSONSerialization.data(withJSONObject: bad)))
        }
    }

    func testStaleHeader() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(try WorkLog.decode(document([], curatedAgo: 3)).header(now: now, calendar: calendar), "Updated 09:27 by Orchestrator")
        XCTAssertFalse(try WorkLog.decode(document([], curatedAgo: 45)).isStale(now: now))
        let stale = try WorkLog.decode(document([], curatedAgo: 46))
        XCTAssertEqual(stale.header(now: now, calendar: calendar), "Not updated since 08:44")
        XCTAssertEqual(try WorkLog.decode(document([], curatedAgo: 24 * 60)).header(now: now, calendar: calendar), "Not updated since 4 Jan, 09:30")
    }

    func testDoneLeavesAfterTwentyFourHours() throws {
        let log = try WorkLog.decode(document([row("new", "done", ago: 23 * 60), row("old", "done", ago: 25 * 60), row("working", "working", ago: 60 * 60)]))
        XCTAssertEqual(log.rows(.done, now: now).map(\.id), ["new"])
        XCTAssertEqual(log.rows(.working, now: now).map(\.id), ["working"], "Only finished work ages out")
    }

    func testOneBadRowNeverHidesTheRest() throws {
        let rows: [Any] = [row("good", "working"), "not a row", ["id": "no-title", "state": "working"], row("odd", "paused"),
                           row("blank", "done", title: "  "), row("good", "done"), row("also-good", "waiting", extra: ["updatedAt": "yesterday", "link": 7])]
        let log = try WorkLog.decode(document(rows))
        XCTAssertEqual(log.rows.map(\.id), ["good", "also-good"])
        XCTAssertEqual(log.skipped, 5)
        XCTAssertNil(log.rows.last?.updatedAt)
    }

    func testReadIsBoundedAndNeverWaitsOnASpecialFile() throws {
        let folder = try home(), file = folder.appendingPathComponent("work-log.json")
        guard case .missing = WorkLogStore.read(file) else { return XCTFail("missing") }
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        let start = Date()
        guard case .bad = WorkLogStore.read(file) else { return XCTFail("fifo") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        let big = folder.appendingPathComponent("big.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: Data(count: WorkLogStore.sizeLimit + 1)))
        guard case .bad(let message) = WorkLogStore.read(big) else { return XCTFail("big") }
        XCTAssertTrue(message.contains("too large"))
    }
    func testOnlySafeWebLinksOpen() {
        XCTAssertEqual(WorkLog.safeLink("https://example.com/a")?.absoluteString, "https://example.com/a")
        XCTAssertNotNil(WorkLog.safeLink("http://example.com"))
        for unsafe in ["file:///sample", "/sample/file", "~/sample", "javascript:alert(1)", "claude://code/new", "https://", "https:///x", "https://name:word@example.com", "example.com"] {
            XCTAssertNil(WorkLog.safeLink(unsafe), unsafe)
        }
    }

    func testMalformedAndPartialFilesKeepTheLastGoodList() throws {
        let good = try full()
        let store = try store(good)
        XCTAssertEqual(store.log?.rows.count, 6); XCTAssertNil(store.problem)
        let broken: [Data] = [Data("not json".utf8), good.prefix(good.count / 2), Data(), Data("[]".utf8),
                              Data(count: WorkLogStore.sizeLimit + 1)]
        for data in broken {
            try write(Data(data), store); store.reload()
            XCTAssertNotNil(store.problem)
            XCTAssertEqual(store.log?.rows.count, 6, "A bad write must not empty the list")
        }
        try write(document([]), store); store.reload()
        XCTAssertNil(store.problem); XCTAssertEqual(store.log?.rows, [])
        let first = try self.store(Data("{".utf8))
        XCTAssertNil(first.log); XCTAssertNotNil(first.problem)
    }

    func testMissingFileIsEmptyAndNeverFallsBackToSessionsOrAsks() throws {
        let home = try home(), folder = home.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"schema":2,"updatedAt":"2026-01-05T09:00:00Z","asks":[{"id":"ask","version":1,"mission":"Sample ask","question":"Which?","kind":"reply","target":{"cli_session_id":"one"},"waiting_on":"user","state":"open","updatedAt":"2026-01-05T09:00:00Z"}]}"#.utf8)
            .write(to: folder.appendingPathComponent("asks.json"))
        try Data("| Ask | Status |\n| Sample log ask | Active |\n".utf8).write(to: folder.appendingPathComponent("asks-log.md"))
        let sessions = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data(#"{"sessionId":"local_one","title":"Sample session"}"#.utf8).write(to: sessions.appendingPathComponent("local_one.json"))
        let store = WorkLogStore(home: home); store.reload()
        XCTAssertNil(store.log); XCTAssertNil(store.problem)
        let (_, host) = try mount(WorkLogView(store: store, fixedNow: now), width: 360)
        let text = labels(host)
        XCTAssertTrue(text.contains("No work log yet"), text)
        XCTAssertTrue(text.contains("Orchestrator"), text)
        for leaked in ["Sample ask", "Sample log ask", "Sample session"] { XCTAssertFalse(text.contains(leaked), leaked) }
        // The module shows only this view, and its files name no other source.
        let sources = repo.appendingPathComponent("macos/Pulsar/Sources/CommandCentre")
        let centre = try String(contentsOf: sources.appendingPathComponent("CommandCentreView.swift"), encoding: .utf8)
        XCTAssertTrue(centre.contains("case .missions: WorkLogView()"))
        for file in ["WorkLog.swift", "WorkLogView.swift"] {
            let code = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            // Open questions in running sessions come in through UserWaits, and no other way.
            let checked = file == "WorkLogView.swift" ? code.replacingOccurrences(of: "UserWaits(log: store.log, sessions: live.snapshot.sessions)", with: "")
                .replacingOccurrences(of: "LiveSessionStore", with: "") : code
            XCTAssertFalse(checked.contains("live.snapshot"), file)
            for other in ["LiveSession", "AgentMapStore", "AnswerInbox.shared", "asks.json", "PermissionCenter", "MissionReader"] {
                XCTAssertFalse(checked.contains(other), file + " uses " + other)
            }
        }
    }

    // MARK: Watching

    func testAtomicRenameAndInPlaceWritesArriveWithoutPolling() async throws {
        let store = try store(full())
        store.start()
        try await waitFor("first read") { store.log?.rows.count == 6 }
        for count in [1, 2, 3] {
            let temporary = store.file.deletingLastPathComponent().appendingPathComponent(".work-log-\(count)")
            try document((0..<count).map { row("r\($0)", "working") }).write(to: temporary)
            XCTAssertEqual(rename(temporary.path, store.file.path), 0)
            try await waitFor("rename \(count)") { store.log?.rows.count == count }
        }
        let handle = try FileHandle(forWritingTo: store.file)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: document([row("only", "done")])); try handle.close()
        try await waitFor("in-place write") { store.log?.rows.map(\.id) == ["only"] }
        try FileManager.default.removeItem(at: store.file)
        try await waitFor("removal") { store.log == nil && store.problem == nil }
    }

    func testFolderCreatedAfterStartIsFound() async throws {
        let store = WorkLogStore(home: try home())
        store.start()
        XCTAssertNil(store.log)
        try await SafeSleep.sleep(.milliseconds(300))
        try write(full(), store)
        try await waitFor("folder and file appear") { store.log?.rows.count == 6 }
        try write(document([row("next", "working")]), store)
        try await waitFor("later rewrite") { store.log?.rows.map(\.id) == ["next"] }
    }

    // MARK: Showing

    private func mount<V: View>(_ view: V, width: CGFloat, height: CGFloat = 620, dark: Bool = false) throws -> (OffscreenTestWindow, NSView) {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        addTeardownBlock { @MainActor in NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        let size = CGSize(width: width, height: height)
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.frame(width: width, height: height).background(DesignTokens.surface)
            .environment(\.colorScheme, dark ? .dark : .light))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        return (window, host)
    }
    private func settle(_ host: NSView) async throws {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(80))
        }
    }
    private func tree(_ value: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        // A native list builds its accessibility rows only for a real client, so walk its row views.
        let children = value is NSTableView || value is NSTableRowView || value is NSTableCellView
            ? (value as! NSView).subviews : value.accessibilityChildren?() ?? []
        return [value] + children.flatMap { tree($0 as AnyObject, depth: depth + 1) }
    }
    private func withAccessibility<T>(_ body: () throws -> T) rethrows -> T {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        return try body()
    }
    private func labels(_ host: NSView) -> String {
        withAccessibility {
            tree(host).flatMap { object -> [String] in
                var found = [String]()
                if let label = object.accessibilityLabel?() { found.append(label) }
                if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
                   let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { found.append(text) }
                return found
            }.joined(separator: "\n")
        }
    }
    private func press(_ prefix: String, in host: NSView) throws {
        try withAccessibility {
            let control = try XCTUnwrap(tree(host).first {
                $0.accessibilityLabel?()?.hasPrefix(prefix) == true && $0.accessibilityRole?() == .button
            }, prefix)
            XCTAssertTrue(control.accessibilityPerformPress?() ?? false, prefix)
        }
    }

    func testRowsReadAloudInOrderAndHaveNoAnswerControls() async throws {
        let store = try store(full())
        let (window, host) = try mount(WorkLogView(store: store, fixedNow: now), width: 360, height: 900)
        try await settle(host)
        let text = labels(host)
        XCTAssertTrue(text.contains("Needs you, Sample palette, Two options are ready., Choose ocean or forest., 10m ago"), text)
        XCTAssertTrue(text.contains("Working, Notebook export"), text)
        // The first header floats while the list is at the top, outside its row views; the images cover it.
        for heading in ["Working · 2", "Waiting on others · 1"] { XCTAssertTrue(text.contains(heading), heading + "\n" + text) }
        XCTAssertTrue(text.contains("by Orchestrator"), text)
        XCTAssertFalse(text.contains("Reading notes") || text.contains("Done today"), "Finished work leaves the list: " + text)
        for removed in ["Copy answer", "Save answer", "Send answer", "Reply", "Edit", "Snooze", "Remote Control", "Open full answer panel"] {
            XCTAssertFalse(text.contains(removed), removed)
        }
        XCTAssertFalse(window.isOnAnyScreen)
    }

    /// Justin, 8 Dec 2026: "clicking anything in missions should pre-populate in the orchestrator,
    /// not open browsers or external apps". A row with a link puts the link in the draft instead.
    func testPressStagesAnOrchestratorDraftWithTheLink() async throws {
        let store = try store(full())
        var drafts = [String](), titles = [String]()
        let (_, host) = try mount(WorkLogView(store: store, draft: { drafts.append($0); titles.append($1) }, fixedNow: now),
                                  width: 520, height: 900)
        try await settle(host)
        try press("Needs you, Sample palette", in: host)
        XCTAssertEqual(drafts, ["Sample palette: Choose ocean or forest."])
        try press("Working, Notebook export", in: host)
        XCTAssertEqual(drafts.last, "Notebook export: Building the archive step. https://example.com/export")
        XCTAssertEqual(titles, ["Sample palette", "Notebook export"])
    }

    func testArrowsAndReturnWorkFromTheKeyboard() async throws {
        let store = try store(full())
        var about = [String]()
        let (window, host) = try mount(WorkLogView(store: store, draft: { _, title in about.append(title) }, fixedNow: now), width: 520, height: 900)
        try await settle(host)
        func table(_ view: NSView) -> NSTableView? { view as? NSTableView ?? view.subviews.lazy.compactMap(table).first }
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(table(host), "Native list")))
        for (code, key) in [(UInt16(125), NSDownArrowFunctionKey), (36, 13)] {
            let text = String(UnicodeScalar(UInt32(key))!)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: code == 125 ? [.function, .numericPad] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
            }
            try await settle(host)
        }
        XCTAssertEqual(about, ["Sample palette"])
        if let output = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output).appendingPathComponent("keyboard-selected.png"))
        }
    }

    func testLongTextWrapsInsteadOfTruncatingAtNarrowWidth() async throws {
        func rowHeight(_ line: String) async throws -> CGFloat {
            let store = try store(document([row("only", "working", line: line)]))
            let (_, host) = try mount(WorkLogView(store: store, fixedNow: now), width: 360, height: 900)
            try await settle(host)
            return try withAccessibility {
                let control = try XCTUnwrap(tree(host).first { $0.accessibilityLabel?()?.hasPrefix("Working, ") == true && $0.accessibilityRole?() == .button })
                let frame = try XCTUnwrap(control.accessibilityFrame?())
                XCTAssertLessThanOrEqual(frame.width, 360)
                return frame.height
            }
        }
        let short = try await rowHeight("Checking notes.")
        let long = try await rowHeight(String(repeating: "Checking every sample note again. ", count: 12))
        XCTAssertLessThan(short, 60, "A plain row is about two lines")
        XCTAssertGreaterThan(long, short + 100, "Text past 140 characters is shown whole, not replaced or cut")
    }

    func testEveryVisibleStateRendersAtNarrowAndWide() async throws {
        let states: [(String, WorkLogStore)] = [
            ("full", try store(full())), ("empty", try store()),
            ("stale", try store(document([row("export", "working", title: "Notebook export", ago: 80), row("calendar", "waiting", title: "Calendar sync", ago: 90)], curatedAgo: 75))),
            ("malformed", try {
                let store = try self.store(full())
                try write(Data("{\"version\": 1, \"rows\": [".utf8), store); store.reload()
                return store
            }()),
            ("malformed-first", try store(Data("{".utf8))),
            ("bad-row", try store(document([row("export", "working", title: "Notebook export"), "broken"])))
        ]
        for (name, store) in states {
            for width: CGFloat in [360, 1000] {
                for dark in [false, true] {
                    let (window, host) = try mount(WorkLogView(store: store, fixedNow: now), width: width, dark: dark)
                    try await settle(host)
                    let text = labels(host)
                    switch name {
                    case "empty": XCTAssertTrue(text.contains("No work log yet"), text)
                    case "stale": XCTAssertTrue(text.contains("Not updated since"), text)
                    case "malformed": XCTAssertTrue(text.contains("last readable list") && text.contains("Sample palette"), text)
                    case "malformed-first": XCTAssertTrue(text.contains("incomplete"), text)
                    case "bad-row": XCTAssertTrue(text.contains("1 item couldn’t be read") && text.contains("Notebook export"), text)
                    default: XCTAssertTrue(text.contains("Sample palette"), text)
                    }
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    XCTAssertFalse(window.isOnAnyScreen)
                    if let output = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output)
                            .appendingPathComponent("\(name)-\(Int(width))-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    // MARK: Shipping

    /// A new user's home: Setup runs, the installed instructions are read, and the writer they
    /// carry produces a file the app shows. Nothing outside the sandbox home is touched.
    func testSetupShipsInstructionsWhoseWriterFillsMissions() async throws {
        let home = try home(), claude = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try ClaudeIntegrationInstaller(claudeDir: claude,
            payloadDir: repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration")).install()
        try ClaudeAddOns.installWorkspaceSkill(claudeDir: claude)
        let store = WorkLogStore(home: home); store.start()
        XCTAssertNil(store.log)

        let rules = try String(contentsOf: claude.appendingPathComponent("skills/pulsar/ORCHESTRATOR.md"), encoding: .utf8)
        for rule in ["~/.claude/pulsar/work-log.json", "`needs_you`, `working`, `waiting` or `done`", "Aim for 3 or fewer", "about every 30",
                     "24 hours", "rename it over", "recurring check-in", "never per session"] {
            XCTAssertTrue(rules.contains(rule), rule)
        }
        let workspace = try String(contentsOf: claude.appendingPathComponent("skills/orbit-workspace/SKILL.md"), encoding: .utf8)
        XCTAssertTrue(workspace.contains("work-log.json") && workspace.contains("recurring check-in"))
        XCTAssertTrue(try String(contentsOf: claude.appendingPathComponent("skills/pulsar/SKILL.md"), encoding: .utf8).contains("work-log.json"))
        XCTAssertTrue(rules.contains("Read the sibling"), "Whole file installed")

        let writer = try XCTUnwrap(rules.components(separatedBy: "```sh\n").dropFirst()
            .compactMap { $0.components(separatedBy: "\n```").first }.first { $0.contains("work-log.json") })
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", writer]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        try await waitFor("The app shows what the writer wrote") { store.log?.rows.count == 4 }
        XCTAssertNil(store.problem); XCTAssertEqual(store.log?.skipped, 0)
        XCTAssertEqual(store.log?.rows.map(\.state), WorkLogRow.State.allCases)
        XCTAssertEqual(store.log?.isStale(now: Date()), false)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.file.deletingLastPathComponent().path).filter { $0.hasPrefix(".work-log-") }, [])
    }

    // MARK: Missions board from the work log

    func testMissionsBoardHasOneItemPerRowNeedsYouFirst() throws {
        let home = try home(), folder = home.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // An older asks file must not win while the work log exists.
        try Data(#"{"version":1,"asks":[{"id":"old","title":"Old ask","status":"Queued"}]}"#.utf8).write(to: folder.appendingPathComponent("asks.json"))
        try document([
            row("export", "working", title: "Notebook export", line: "Building the archive step.", ago: 2, extra: ["link": "https://example.com/export"]),
            row("palette", "needs_you", title: "Sample palette", line: "Two options are ready.", ago: 9, extra: ["needs": "Choose ocean or forest."])
        ]).write(to: folder.appendingPathComponent("work-log.json"))
        let source = MissionReader(home: home).read(settings: MissionSettings(), now: now)
        XCTAssertNil(source.error)
        XCTAssertEqual(source.source, folder.appendingPathComponent("work-log.json").path)
        let board = MissionEngine.reconcile(source, live: LiveSessionsSnapshot(), now: now)
        XCTAssertEqual(board.missions.map(\.id), ["palette", "export"])
        XCTAssertEqual(board.visible.map(\.title), ["Sample palette", "Notebook export"])
        XCTAssertEqual(board.missions.map(\.column), [.waiting, .active])
        XCTAssertEqual(board.missions[0].summary, "Choose ocean or forest.")
        XCTAssertEqual(board.missions[1].summary, "Building the archive step.")
        XCTAssertEqual(board.missions[1].latest.links, ["https://example.com/export"])
        // A click drafts the PR 28 message to the Orchestrator, link included.
        XCTAssertEqual(MissionLinks.prompt(title: board.missions[1].title, detail: board.missions[1].summary, url: URL(string: board.missions[1].latest.links[0])),
                       "Notebook export: Building the archive step. https://example.com/export")
        // asks.json is only a fallback when the work log is missing.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("work-log.json"))
        XCTAssertEqual(MissionReader(home: home).read(settings: MissionSettings(), now: now).missions.first?.title, "Old ask")
    }

    func testMissionsUpdatedTimeIsTheNewestUpdatedAt() throws {
        // curatedAt is four hours old; one row changed two minutes ago.
        let log = try WorkLog.decode(document([
            row("a", "working", ago: 90), row("b", "needs_you", ago: 2, extra: ["needs": "Pick one."]), row("c", "waiting", ago: 30)
        ], curatedAgo: 240))
        let newest = now.addingTimeInterval(-2 * 60)
        XCTAssertEqual(log.latestUpdate, newest)
        XCTAssertEqual(MissionReader.board(log, settings: MissionSettings(), source: nil, now: now).updatedAt, newest)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertFalse(log.isStale(now: now))
        XCTAssertEqual(log.header(now: now, calendar: calendar), "Updated 09:28 by Orchestrator")
        // A top-level updatedAt newer than every row also counts.
        let root = try JSONSerialization.data(withJSONObject: ["version": 1, "curatedAt": stamp(240), "updatedAt": stamp(1), "rows": [row("a", "working", ago: 90)]])
        XCTAssertEqual(try WorkLog.decode(root).latestUpdate, now.addingTimeInterval(-60))
    }

    func testChangingTheWorkLogUpdatesTheMissionsBoard() async throws {
        let workLog = try store(document([row("first", "working", title: "First piece", ago: 5)]))
        let map = AgentMapStore()
        map.watchWorkLog(workLog)
        try await waitFor("The board shows the first log") { map.missions.missions.map(\.title) == ["First piece"] }
        try document([row("first", "working", title: "First piece", ago: 5),
                      row("second", "needs_you", title: "Second piece", ago: 1, extra: ["needs": "Say yes."])]).write(to: workLog.file, options: .atomic)
        try await waitFor("The board follows the rewrite") { map.missions.missions.map(\.title) == ["Second piece", "First piece"] }
        XCTAssertEqual(map.missions.updatedAt, now.addingTimeInterval(-60))
        XCTAssertEqual(map.missions.missions.first?.column, .waiting)
    }
}
