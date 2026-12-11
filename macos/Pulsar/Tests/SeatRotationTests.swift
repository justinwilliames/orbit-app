import XCTest
@testable import Pulsar

/// Daily Orchestrator seat rotation (Justin, 10 Dec 2026): trigger maths, the atomic config
/// switch, the handover timeout path, and the readers that must follow the new seat id.
@MainActor
final class SeatRotationTests: XCTestCase {
    private func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func tempHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("seat-rotation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func write(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    private func config(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    // MARK: Trigger maths

    func testBoundaryIsFourAmBrisbaneEveryDayOfTheYear() {
        // Brisbane keeps UTC+10 all year: 04:00 there is 18:00 UTC the day before, in every
        // month, including the weeks Sydney and Melbourne are on daylight time.
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        for month in 1...12 {
            let now = utc(String(format: "2026-%02d-15T03:00:00Z", month))
            let boundary = SeatRotationClock.todaysBoundary(now, hour: 4, minute: 0)
            XCTAssertEqual(boundary, utc(String(format: "2026-%02d-14T18:00:00Z", month)), "month \(month)")
            XCTAssertEqual(utcCalendar.component(.hour, from: boundary), 18)
        }
        // The first Sunday in October and April, when south-east Australia changes its clocks.
        XCTAssertEqual(SeatRotationClock.todaysBoundary(utc("2026-10-04T01:00:00Z"), hour: 4, minute: 0), utc("2026-10-03T18:00:00Z"))
        XCTAssertEqual(SeatRotationClock.todaysBoundary(utc("2026-04-05T01:00:00Z"), hour: 4, minute: 0), utc("2026-04-04T18:00:00Z"))
        XCTAssertEqual(SeatRotationClock.timeZone.secondsFromGMT(for: utc("2026-01-01T00:00:00Z")), 36000)
        XCTAssertEqual(SeatRotationClock.timeZone.secondsFromGMT(for: utc("2026-07-01T00:00:00Z")), 36000)
    }

    func testBrisbaneDayIsUsedNotTheMachineDay() {
        // 23:30 UTC on the 9th is 09:30 on the 10th in Brisbane.
        XCTAssertEqual(SeatRotationClock.dayStamp(utc("2026-12-09T23:30:00Z")), "2026-12-10")
        XCTAssertEqual(SeatRotationClock.dayStamp(utc("2026-12-09T13:59:59Z")), "2026-12-09")
        XCTAssertEqual(SeatRotationClock.dayStamp(utc("2026-12-09T14:00:00Z")), "2026-12-10")
        // 00:30 Brisbane on the 10th: today's boundary is still ahead, so nothing is due yet.
        let early = utc("2026-12-09T14:30:00Z")
        XCTAssertEqual(SeatRotationClock.todaysBoundary(early, hour: 4, minute: 0), utc("2026-12-09T18:00:00Z"))
        XCTAssertFalse(SeatRotationClock.isDue(now: early, seatCreatedAt: utc("2026-12-01T00:00:00Z"),
                                               lastAttemptAt: nil, settings: SeatRotationSettings()))
    }

    func testDueExactlyAtTheBoundaryAndOnlyForASeatCreatedBeforeIt() {
        var s = SeatRotationSettings(); s.enabled = true
        let boundary = utc("2026-12-09T18:00:00Z") // 04:00 on 10 Dec in Brisbane
        let oldSeat = utc("2026-12-09T08:00:00Z")
        XCTAssertFalse(SeatRotationClock.isDue(now: boundary.addingTimeInterval(-1), seatCreatedAt: oldSeat, lastAttemptAt: nil, settings: s))
        XCTAssertTrue(SeatRotationClock.isDue(now: boundary, seatCreatedAt: oldSeat, lastAttemptAt: nil, settings: s))
        XCTAssertTrue(SeatRotationClock.isDue(now: boundary.addingTimeInterval(9 * 3600), seatCreatedAt: oldSeat, lastAttemptAt: nil, settings: s))
        XCTAssertTrue(SeatRotationClock.isDue(now: boundary, seatCreatedAt: boundary.addingTimeInterval(-1), lastAttemptAt: nil, settings: s))
        XCTAssertFalse(SeatRotationClock.isDue(now: boundary, seatCreatedAt: boundary, lastAttemptAt: nil, settings: s),
                       "A seat started at 04:00 is already today's seat")
        XCTAssertFalse(SeatRotationClock.isDue(now: boundary.addingTimeInterval(60), seatCreatedAt: nil, lastAttemptAt: nil, settings: s))
        // One attempt per day, even a failed one: yesterday's attempt does not block today.
        XCTAssertFalse(SeatRotationClock.isDue(now: boundary.addingTimeInterval(3600), seatCreatedAt: oldSeat,
                                               lastAttemptAt: boundary.addingTimeInterval(60), settings: s))
        XCTAssertTrue(SeatRotationClock.isDue(now: boundary.addingTimeInterval(3600), seatCreatedAt: oldSeat,
                                              lastAttemptAt: boundary.addingTimeInterval(-60), settings: s))
        var off = s; off.enabled = false
        XCTAssertFalse(SeatRotationClock.isDue(now: boundary, seatCreatedAt: oldSeat, lastAttemptAt: nil, settings: off))
        var six = s; six.hour = 6; six.minute = 30
        XCTAssertEqual(SeatRotationClock.todaysBoundary(boundary, hour: six.hour, minute: six.minute), utc("2026-12-09T20:30:00Z"))
        XCTAssertFalse(SeatRotationClock.isDue(now: boundary, seatCreatedAt: oldSeat, lastAttemptAt: nil, settings: six))
    }

    func testCompactionTriggerIsOffByDefaultAndThrottled() {
        let now = utc("2026-12-10T02:00:00Z")
        XCTAssertFalse(SeatRotationClock.compactionDue(compactions: 99, now: now, lastAttemptAt: nil, settings: SeatRotationSettings()))
        var s = SeatRotationSettings(); s.compactionLimit = 3
        XCTAssertFalse(SeatRotationClock.compactionDue(compactions: 2, now: now, lastAttemptAt: nil, settings: s))
        XCTAssertTrue(SeatRotationClock.compactionDue(compactions: 3, now: now, lastAttemptAt: nil, settings: s))
        XCTAssertFalse(SeatRotationClock.compactionDue(compactions: 3, now: now, lastAttemptAt: now.addingTimeInterval(-600), settings: s))
    }

    func testSettingsDefaultOffAtFourAndRoundTrip() {
        let name = "PulsarTests.seatRotation." + UUID().uuidString, defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = SeatRotationSettings.load(defaults)
        XCTAssertFalse(fresh.enabled); XCTAssertEqual(fresh.hour, 4); XCTAssertEqual(fresh.minute, 0); XCTAssertEqual(fresh.compactionLimit, 0)
        var changed = fresh; changed.enabled = true; changed.hour = 5; changed.compactionLimit = 4
        changed.save(defaults)
        XCTAssertEqual(SeatRotationSettings.load(defaults), changed)
    }

    func testCompactionsAreCountedFromTheTranscript() throws {
        let file = try tempHome().appendingPathComponent("t.jsonl")
        let line = #"{"type":"system","subtype":"compact_boundary"}"# + "\n"
        try (line + #"{"type":"user"}"# + "\n" + line).write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(SeatRecords.compactions(transcript: file), 2)
    }

    // MARK: Atomic config write

    func testSwitchKeepsEveryOtherKeyAndReplacesTheFileAtomically() throws {
        let home = try tempHome()
        let url = home.appendingPathComponent(".claude/command-centre.json")
        let original: [String: Any] = ["chiefOfStaffSessionId": "local_old", "commandCentreSessionId": "local_router",
            "retiredSessionIds": ["local_older"], "regions": ["AU", "NZ"], "drones": ["x": "nova"],
            "programLinks": ["p": "https://example.com"], "unknown": ["nested": 42], "stalledAfterMinutes": 12]
        try write(original, to: url)
        let before = try FileHandle(forReadingFrom: url)
        defer { try? before.close() }
        let at = utc("2026-12-09T18:05:00Z")
        try SeatRotationConfig.writeAtomically(
            SeatRotationConfig.switched(Data(contentsOf: url), from: "local_old", to: "local_new", at: at), to: url)

        var expected = original
        expected["chiefOfStaffSessionId"] = "local_new"
        expected["retiredSessionIds"] = ["local_older", "local_old"]
        expected["retiredSeats"] = [["id": "local_old", "retiredAt": "2026-12-09T18:05:00Z", "successor": "local_new"]]
        XCTAssertEqual(try config(url) as NSDictionary, expected as NSDictionary)
        XCTAssertEqual(SeatRotationConfig.retiredSeats(in: try Data(contentsOf: url)),
                       [.init(id: "local_old", retiredAt: at, successor: "local_new")])
        // Rename, not an in-place rewrite: a reader holding the old file still sees it whole.
        let old = try XCTUnwrap(JSONSerialization.jsonObject(with: before.readDataToEndOfFile()) as? [String: Any])
        XCTAssertEqual(old["chiefOfStaffSessionId"] as? String, "local_old")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["command-centre.json"], "No temp file is left behind")
    }

    func testSwitchRefusesAChangedSeatOrBadConfigAndWritesNothing() throws {
        let data = try JSONSerialization.data(withJSONObject: ["chiefOfStaffSessionId": "local_other"])
        XCTAssertThrowsError(try SeatRotationConfig.switched(data, from: "local_old", to: "local_new", at: Date())) {
            XCTAssertEqual($0 as? SeatRotationConfig.Failure, .seatChanged(current: "local_other"))
        }
        XCTAssertThrowsError(try SeatRotationConfig.switched(Data("nope".utf8), from: "a", to: "b", at: Date()))
        XCTAssertThrowsError(try SeatRotationConfig.switched(Data(#"{"chiefOfStaffSessionId":"a","retiredSessionIds":7}"#.utf8),
                                                             from: "a", to: "b", at: Date()))
        XCTAssertThrowsError(try SeatRotationConfig.switched(Data(#"{"chiefOfStaffSessionId":"local_a"}"#.utf8),
                                                             from: "local_a", to: "a", at: Date())) {
            XCTAssertEqual($0 as? SeatRotationConfig.Failure, .sameSeat)
        }
    }

    // MARK: Handover and the whole run

    private final class Fake {
        var now: Date
        var sent: [String] = []
        var opened: [String] = []
        var sleeps = 0
        var newSeat: String?
        var newSeatAfterSleeps = 0
        init(now: Date) { self.now = now }
    }

    private func environment(home: URL, fake: Fake, deliver: Bool = true,
                             onSend: @escaping (String) -> Void = { _ in }) -> SeatRotationEnvironment {
        SeatRotationEnvironment(
            home: home,
            configURL: home.appendingPathComponent(".claude/command-centre.json"),
            now: { fake.now },
            sleep: { fake.now = fake.now.addingTimeInterval($0); fake.sleeps += 1 },
            sendToSeat: { fake.sent.append($0); onSend($0); return deliver },
            openNewSeat: { fake.opened.append($0); return true },
            findNewSeat: { token, _, _ in
                XCTAssertTrue(fake.opened.last?.contains("[pulsar-rotation:\(token)]") == true)
                return fake.sleeps >= fake.newSeatAfterSleeps ? fake.newSeat : nil
            })
    }

    func testHandoverTimeoutStillRotatesAndPointsTheNewSeatAtTheLatestHandover() async throws {
        let home = try tempHome()
        let url = home.appendingPathComponent(".claude/command-centre.json")
        try write(["chiefOfStaffSessionId": "local_old", "commandCentreSessionId": "local_router", "regions": ["AU"]], to: url)
        let fake = Fake(now: utc("2026-12-09T18:10:00Z"))
        fake.newSeat = "local_new"
        var settings = SeatRotationSettings(); settings.handoverTimeout = 300
        let outcome = await SeatRotation.run(oldSeat: "local_old", settings: settings,
                                             env: environment(home: home, fake: fake), token: "tok123")
        XCTAssertEqual(outcome, .rotated(newSeat: "local_new", handoverWritten: false))
        // It waited the whole timeout, polling, before giving up on the handover.
        XCTAssertGreaterThanOrEqual(fake.now.timeIntervalSince(utc("2026-12-09T18:10:00Z")), 300)
        let handover = home.appendingPathComponent("Library/Application Support/Claude/side-session-notes/local_old/handover-2026-12-10.md")
        let request = try XCTUnwrap(fake.sent.first)
        XCTAssertTrue(request.contains(handover.path))
        XCTAssertTrue(request.contains(".claude/pulsar/work-log.json"))
        XCTAssertTrue(request.contains("Never archive or stop yourself"))
        let prompt = try XCTUnwrap(fake.opened.first)
        XCTAssertTrue(prompt.contains("did not write its handover in time"))
        XCTAssertTrue(prompt.contains("side-session-notes/local_old"))
        XCTAssertTrue(prompt.contains(".claude/skills/pulsar/ORCHESTRATOR.md"))
        XCTAssertTrue(prompt.contains(".claude/pulsar/work-log.json"))
        XCTAssertTrue(prompt.contains("Run nothing else"))
        XCTAssertFalse(prompt.contains(handover.path), "A handover that was never written is not named")
        let after = try config(url)
        XCTAssertEqual(after["chiefOfStaffSessionId"] as? String, "local_new")
        XCTAssertEqual(after["commandCentreSessionId"] as? String, "local_router")
        XCTAssertEqual(after["regions"] as? [String], ["AU"])
    }

    func testAWrittenHandoverIsNamedInTheNewSeatsPrompt() async throws {
        let home = try tempHome()
        try write(["chiefOfStaffSessionId": "local_old"], to: home.appendingPathComponent(".claude/command-centre.json"))
        let fake = Fake(now: Date())
        fake.newSeat = "local_new"
        let handover = SeatRecords.handoverURL(home: home, seat: "local_old", day: SeatRotationClock.dayStamp(fake.now))
        let env = environment(home: home, fake: fake) { _ in
            try? FileManager.default.createDirectory(at: handover.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("handover".utf8).write(to: handover)
        }
        let outcome = await SeatRotation.run(oldSeat: "local_old", settings: SeatRotationSettings(), env: env, token: "t")
        XCTAssertEqual(outcome, .rotated(newSeat: "local_new", handoverWritten: true))
        XCTAssertTrue(try XCTUnwrap(fake.opened.first).contains("2. " + handover.path))
    }

    func testAFailedSendSkipsTheWaitAndNoNewSeatLeavesTheConfigAlone() async throws {
        let home = try tempHome()
        let url = home.appendingPathComponent(".claude/command-centre.json")
        try write(["chiefOfStaffSessionId": "local_old", "x": 1], to: url)
        let before = try Data(contentsOf: url)
        let fake = Fake(now: Date())
        var settings = SeatRotationSettings(); settings.newSeatTimeout = 10
        let outcome = await SeatRotation.run(oldSeat: "local_old", settings: settings,
                                             env: environment(home: home, fake: fake, deliver: false), token: "t")
        XCTAssertEqual(outcome, .noNewSeat(handoverWritten: false))
        XCTAssertEqual(fake.opened.count, 1, "The new seat is still started when the old one can't be reached")
        XCTAssertLessThanOrEqual(fake.sleeps, 6, "Only the new-seat wait polled; the handover wait was skipped")
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testNewSeatIsFoundByItsTokenAmongSessionsCreatedSinceTheStart() throws {
        let home = try tempHome()
        let since = Date()
        let ms = { (d: Date) in NSNumber(value: d.timeIntervalSince1970 * 1000) }
        let sessions = "Library/Application Support/Claude/claude-code-sessions/acct/org"
        for (id, cli, created, text) in [("local_old", "c-old", since.addingTimeInterval(-86400), "[pulsar-rotation:abc]"),
                                         ("local_stale", "c-stale", since.addingTimeInterval(-60), "[pulsar-rotation:abc]"),
                                         ("local_other", "c-other", since.addingTimeInterval(5), "hello"),
                                         ("local_new", "c-new", since.addingTimeInterval(9), "start\n[pulsar-rotation:abc]")] {
            try write(["sessionId": id, "cliSessionId": cli, "createdAt": ms(created)],
                      to: home.appendingPathComponent("\(sessions)/\(id).json"))
            let transcript = home.appendingPathComponent(".claude/projects/p/\(cli).jsonl")
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: transcript)
        }
        XCTAssertEqual(SeatRecords.findNewSeat(home: home, token: "abc", since: since, excluding: "local_old"), "local_new")
        XCTAssertNil(SeatRecords.findNewSeat(home: home, token: "zzz", since: since, excluding: "local_old"))
        XCTAssertEqual(SeatRecords.createdAt(home: home, id: "local_new")?.timeIntervalSince1970 ?? 0,
                       since.addingTimeInterval(9).timeIntervalSince1970, accuracy: 0.01)
    }

    // MARK: Everything that keys off the seat id follows the switch

    func testPanelRoutingAndMapFollowTheNewSeat() async throws {
        let home = try tempHome()
        let url = home.appendingPathComponent(".claude/command-centre.json")
        try write(["commandCentreSessionId": "local_router", "chiefOfStaffSessionId": "local_old"], to: url)
        for id in ["router", "old", "new"] {
            try write(["sessionId": "local_" + id, "cliSessionId": id, "title": id, "isRunning": true],
                      to: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/o/local_\(id).json"))
        }
        let reader = RoutingFlowReader(home: home, minimumPollInterval: 0)
        let first = await reader.read()
        XCTAssertEqual(first.team?.id, "local_old")
        XCTAssertEqual(ChiefOfStaffWebModel.readChiefOfStaffSessionId(configURL: url), "local_old")
        XCTAssertEqual(OrchestratorSeat.registeredID(home: home), "local_old")

        // The panel watches the config's folder; an atomic rename must raise an event there.
        let changed = expectation(description: "folder event")
        changed.assertForOverFulfill = false
        let fd = Darwin.open(url.deletingLastPathComponent().path, O_EVTONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { changed.fulfill(); source.cancel() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()

        let fake = Fake(now: Date())
        fake.newSeat = "local_new"
        var settings = SeatRotationSettings(); settings.handoverTimeout = 0
        var switchedTo: String?
        var env = environment(home: home, fake: fake)
        env.seatSwitched = { switchedTo = $0 }
        let outcome = await SeatRotation.run(oldSeat: "local_old", settings: settings, env: env, token: "t")
        XCTAssertEqual(outcome, .rotated(newSeat: "local_new", handoverWritten: false))
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertEqual(switchedTo, "local_new")

        XCTAssertEqual(ChiefOfStaffWebModel.readChiefOfStaffSessionId(configURL: url), "local_new")
        XCTAssertEqual(SetupStatus.seatIDs(home: home)[SetupStatus.Seat.orchestrator.rawValue], "local_new")
        XCTAssertEqual(OrchestratorSeat.registeredID(home: home), "local_new")
        let (loaded, _) = CommandCentreConfig.load(from: url)
        XCTAssertEqual(loaded.chiefOfStaffSessionId, "local_new")
        XCTAssertEqual(loaded.commandCentreSessionId, "local_router")
        XCTAssertTrue(loaded.retiredSessionIds.contains("local_old"), "The map and asks leave the retired seat out")
        let second = await reader.read()
        XCTAssertEqual(second.team?.id, "local_new")
        XCTAssertEqual(second.seat?.id, "local_router")
        XCTAssertEqual(second.sources["local_old"]?.isRetired, true)
        XCTAssertEqual(second.sources["local_new"]?.isRetired, false)
    }

    func testShippedRulesDescribeBothSidesOfARotation() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let rules = try String(contentsOf: repo.appendingPathComponent("ORCHESTRATOR.md"), encoding: .utf8)
        let section = try XCTUnwrap(rules.components(separatedBy: "## 11. Seat rotation").last?
            .components(separatedBy: "## Changing this file").first)
        XCTAssertTrue(section.contains("The old seat"))
        XCTAssertTrue(section.contains("The new seat"))
        XCTAssertTrue(section.contains("Never archives or stops itself"))
        XCTAssertTrue(section.contains("handover-<date>.md"))
    }
}
