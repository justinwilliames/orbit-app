import XCTest
@testable import Pulsar

/// `usage.limit`: the moment an account hits its usage limit, as a local event and in
/// the System health usage row.
final class UsageLimitEventTests: XCTestCase {
    private let zone = TimeZone(identifier: "Australia/Brisbane")!
    private let now = Date(timeIntervalSince1970: 1796612880) // Mon 7 Dec 2026 1:08 pm Brisbane

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func events(in directory: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func testRecordLimitEmitsEventWithAccountWindowAndResetAndShowsInUsageRow() throws {
        let home = try tempRoot(), eventsDir = try tempRoot()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: eventsDir) }
        let log = LocalEvents(directory: eventsDir, mirror: false, clock: { self.now })
        let wire: [String: Any] = ["type": "rate_limit_event",
                                   "rate_limit_info": ["status": "rejected", "rateLimitType": "five_hour", "resetsAt": 1796620200]]
        AccountUsage.recordLimit(account: "work", object: wire, home: home, events: log, now: now)
        XCTAssertTrue(log.flush())

        let recorded = try events(in: eventsDir).filter { $0["name"] as? String == "usage.limit" }
        XCTAssertEqual(recorded.count, 1)
        let event = try XCTUnwrap(recorded.first)
        XCTAssertEqual(event["surface"] as? String, "usage")
        XCTAssertEqual(event["target"] as? String, "work")
        let props = try XCTUnwrap(event["props"] as? [String: Any])
        XCTAssertEqual(props["account"] as? String, "work")
        XCTAssertEqual(props["window"] as? String, "five_hour")
        XCTAssertEqual(props["resets_at"] as? Double, 1796620200)
        XCTAssertEqual(event["ts"] as? Double, now.timeIntervalSince1970)

        let limit = try XCTUnwrap(AccountUsage.readLimit(account: "work", home: home))
        XCTAssertEqual(limit, AccountUsageLimit(account: "work", at: now.timeIntervalSince1970, window: "five_hour", resetsAt: 1796620200))
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: AccountUsage.limitFile(account: "work", home: home).path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)

        let lines = AccountUsage.lines(accounts: ["work"], home: home, now: now.addingTimeInterval(600), timeZone: zone)
        XCTAssertEqual(lines, ["Main · no usage seen yet", "work · no usage seen yet · limit hit 1:08 pm"])
        for line in lines { XCTAssertEqual(UserFacingText.line(line), line, "Lines pass the presentation filter unchanged") }
    }

    func testLimitWithoutDetailsStillRecordsAndOldLimitsDropOffTheRow() throws {
        let home = try tempRoot(), eventsDir = try tempRoot()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: eventsDir) }
        let log = LocalEvents(directory: eventsDir, mirror: false, clock: { self.now })
        AccountUsage.recordLimit(account: "default", object: nil, home: home, events: log, now: now)
        XCTAssertTrue(log.flush())
        let props = try XCTUnwrap(try events(in: eventsDir).first { $0["name"] as? String == "usage.limit" }?["props"] as? [String: Any])
        XCTAssertEqual(props["account"] as? String, "default")
        XCTAssertNil(props["window"]); XCTAssertNil(props["resets_at"])

        let tomorrow = now.addingTimeInterval(86_400)
        XCTAssertEqual(AccountUsage.lines(accounts: [], home: home, now: tomorrow, timeZone: zone),
                       ["Main · no usage seen yet · limit hit Mon 1:08 pm"])
        let nextWeek = now.addingTimeInterval(AccountUsage.limitShownFor + 60)
        XCTAssertEqual(AccountUsage.lines(accounts: [], home: home, now: nextWeek, timeZone: zone),
                       ["Main · no usage seen yet"])
    }

    func testInvalidAccountNameRecordsNothing() throws {
        let home = try tempRoot(), eventsDir = try tempRoot()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: eventsDir) }
        let log = LocalEvents(directory: eventsDir, mirror: false)
        AccountUsage.recordLimit(account: "../escape", home: home, events: log, now: now)
        log.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: eventsDir.appendingPathComponent("events.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AccountUsage.directory(home: home).path))
    }

    @MainActor
    func testChatLimitRecordsTheLimitForTheChatAccount() throws {
        let home = try tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = NativeChatModel(transport: UsageLimitTransport(), cwd: home, accounts: ClaudeAccounts(home: home),
                                    permissions: PermissionCenter(home: home), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.changeAccount(ClaudeAccount("work")!)
        XCTAssertNil(AccountUsage.readLimit(account: "work", home: home))
        model.receive(try ChatWire.line(["type": "rate_limit_event",
            "rate_limit_info": ["status": "rejected", "rateLimitType": "seven_day", "resetsAt": 1796857200]]))
        XCTAssertTrue(model.waitingForUsageReset)
        let limit = try XCTUnwrap(AccountUsage.readLimit(account: "work", home: home))
        XCTAssertEqual(limit.account, "work")
        XCTAssertEqual(limit.window, "seven_day")
        XCTAssertEqual(limit.resetsAt, 1796857200)
        // A second limit signal while already waiting does not record again.
        let first = limit.at
        model.receive(try ChatWire.line(["type": "rate_limit_event", "rate_limit_info": ["status": "rejected"]]))
        XCTAssertEqual(AccountUsage.readLimit(account: "work", home: home)?.at, first)
        XCTAssertEqual(AccountUsage.readLimit(account: "work", home: home)?.window, "seven_day")
        model.disconnect()
    }
}

/// A transport that never starts a process; the test feeds stream lines directly.
private final class UsageLimitTransport: ChatTransport {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        AsyncStream { _ in }
    }
    func write(_ data: Data) throws {}
    func interrupt() throws {}
    func stop() {}
}
