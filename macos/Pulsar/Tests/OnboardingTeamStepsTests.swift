import XCTest
@testable import Pulsar

/// Part two of first-run setup: the drone steps. Logic only, no snapshots. Every test
/// uses in-memory settings and a temporary context folder, never the real one.
@MainActor
final class OnboardingTeamStepsTests: XCTestCase {
    private var integration: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/claude-integration", isDirectory: true)
    }
    private var shippedData: TeamSetupData { TeamSetupData.load(from: integration.appendingPathComponent("context")) }
    private var shippedCatalog: ToolkitCatalog { try! ToolkitCatalog.load(from: integration.appendingPathComponent("toolkits")) }

    private func defaults() -> UserDefaults { TestDefaults.suite("OnboardingTeamStepsTests.\(UUID().uuidString)")! }

    private func store() throws -> DroneContextStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("team-steps-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return DroneContextStore(root: root, knownDrones: Set(DroneRegistry.categories), timeZone: TimeZone(identifier: "UTC")!)
    }

    private func model(_ defaults: UserDefaults, _ store: DroneContextStore) -> OnboardingTeamModel {
        OnboardingTeamModel(defaults: defaults, store: store, data: shippedData, catalog: shippedCatalog)
    }

    func testSixStepsAfterTheNineAndThePartOneEnumIsUnchanged() {
        XCTAssertEqual(OnboardingStep.allCases.count, 9)
        XCTAssertEqual(TeamStep.allCases.map(\.title),
                       ["Meet the team", "Pick your drones", "About you", "Brief your drones", "Connect tools", "First task"])
    }

    func testDefaultPicksAreIrisEchoVectorWithPulsarAlwaysOn() throws {
        let team = model(defaults(), try store())
        XCTAssertEqual(team.picks, ["iris", "echo", "vector"])
        XCTAssertEqual(team.active, ["pulsar", "iris", "echo", "vector"])
        XCTAssertTrue(team.isPicked("pulsar"))
        XCTAssertNil(team.step, "part two starts only when the user moves past part one")
    }

    func testOnlyVersionOneDronesArePickableAndPicksPersist() throws {
        XCTAssertEqual(DroneRegistry.categories.count, 10)
        for drone in DroneRegistry.categories {
            XCTAssertEqual(TeamSetup.isPickable(drone), ["iris", "echo", "vector"].contains(drone), drone)
            XCTAssertNotNil(TeamSetup.promises[drone], "every drone has a one-line promise: \(drone)")
        }
        // Ready means it has a pack in toolkits.json.
        XCTAssertEqual(TeamSetup.readyDrones, Set(shippedCatalog.toolkits.map(\.drone)))

        let settings = defaults(), store = try store()
        let team = model(settings, store)
        team.toggle("nova"); team.toggle("pulsar"); team.toggle("meridian")
        XCTAssertEqual(team.picks, ["iris", "echo", "vector"])
        team.toggle("echo")
        XCTAssertEqual(team.picks, ["iris", "vector"])
        XCTAssertEqual(model(settings, store).picks, ["iris", "vector"], "the choice is saved in settings")
        team.toggle("echo")
        XCTAssertEqual(model(settings, store).picks, ["iris", "echo", "vector"])
        // A stored name that is not ready is dropped on read.
        settings.set(["nova", "iris"], forKey: TeamSetup.picksKey)
        XCTAssertEqual(model(settings, store).picks, ["iris"])
    }

    func testStepsPersistAndSkipMovesOn() throws {
        let settings = defaults(), store = try store()
        let team = model(settings, store)
        team.start()
        XCTAssertEqual(team.step, .meet)
        team.skip(.meet)
        XCTAssertEqual(team.step, .pick)
        XCTAssertEqual(model(settings, store).step, .pick)
        XCTAssertTrue(model(settings, store).skipped.contains(.meet))
        team.back(); team.back()
        XCTAssertNil(team.step, "back from the first step returns to part one")
        team.step = .firstTask
        team.finished()
        XCTAssertNil(settings.object(forKey: TeamSetup.stepKey))
    }

    func testAboutYouSavesAndPrefills() throws {
        let store = try store(), settings = defaults()
        let team = model(settings, store)
        XCTAssertTrue(team.about.isEmpty)
        XCTAssertFalse(team.done(.aboutYou))
        team.about = AboutYou(role: "Founder", business: "A small online shop", audience: "Home cooks",
                              tools: "An email platform", tone: "Plain and warm", neverDo: "Never promise dates.")
        team.saveAbout()
        XCTAssertEqual(store.readAboutYou(), team.about)
        XCTAssertTrue(team.done(.aboutYou))
        let again = model(settings, store)
        XCTAssertEqual(again.about.role, "Founder", "the form prefills from readAboutYou()")
        XCTAssertEqual(again.about.neverDo, "Never promise dates.")
    }

    func testBriefingWritesApprovedBrainEntriesOnce() throws {
        let store = try store()
        let team = model(defaults(), store)
        XCTAssertEqual(team.briefable, ["iris", "echo", "vector"], "up to three drones")
        team.setAnswer("iris", 0, "An email platform is the main one.")
        team.setAnswer("iris", 2, "The welcome program, to lift first purchases.")
        team.saveBriefing()

        let brain = try store.brain(for: "iris")
        XCTAssertTrue(brain.contains("- Approved: yes"))
        XCTAssertTrue(brain.contains("A: An email platform is the main one."))
        XCTAssertTrue(brain.contains("Q: " + shippedData.questions["iris"]![0]))
        XCTAssertFalse(brain.contains("Q: " + shippedData.questions["iris"]![1]), "a blank answer is left out")
        XCTAssertEqual(try store.proposals(for: "iris").map(\.status), [.approved])
        XCTAssertTrue(store.pendingProposals().isEmpty)
        XCTAssertEqual(try store.brain(for: "echo"), "", "a drone with no answers keeps an empty brain and asks on first use")
        XCTAssertTrue(team.done(.brief))

        team.saveBriefing()
        XCTAssertEqual(try store.proposals(for: "iris").count, 1, "saving again does not write twice")
    }

    func testBriefableFallsBackToPulsarWhenFewerPicks() {
        let questions = shippedData.questions
        XCTAssertEqual(TeamSetup.briefable(picks: ["vector"], questions: questions), ["vector", "pulsar"])
        XCTAssertEqual(TeamSetup.briefable(picks: [], questions: questions), ["pulsar"])
        XCTAssertEqual(TeamSetup.briefable(picks: ["iris", "echo", "vector"], questions: questions).count, 3)
    }

    func testConnectorsListedOnlyForPickedDrones() {
        let catalog = shippedCatalog
        XCTAssertTrue(TeamSetup.connectors(for: TeamSetup.active(picks: ["echo", "vector"]), catalog: catalog).isEmpty,
                      "Echo, Vector and Pulsar need no keys")
        let iris = TeamSetup.connectors(for: TeamSetup.active(picks: ["iris"]), catalog: catalog).map(\.id)
        XCTAssertTrue(iris.contains("braze"))
        XCTAssertFalse(iris.contains("figma"), "a connector only another drone uses is not offered")
        XCTAssertFalse(iris.contains("google_ai"))
        XCTAssertEqual(iris.count, Set(iris).count, "each connector once")
        XCTAssertTrue(TeamSetup.connectors(for: ["iris"], catalog: nil).isEmpty)
    }

    func testFirstTasksAreReadOnlyNameTheDroneAndOnlyDraft() throws {
        let data = shippedData
        XCTAssertEqual(data.readOnlyLine, "Read only: do not change files, send or publish anything.")
        XCTAssertEqual(Set(data.firstTasks.keys), ["pulsar", "iris", "echo", "vector"])
        for (drone, task) in data.firstTasks {
            XCTAssertTrue(task.contains(data.readOnlyLine), drone)
            let draft = TeamSetup.firstTaskDraft(drone: drone, task: task)
            XCTAssertTrue(draft.contains(data.readOnlyLine), drone)
            XCTAssertTrue(draft.contains(TeamSetup.personaName(drone)), drone)
        }
        XCTAssertTrue(data.firstTasks["iris"]!.hasPrefix("Audit one lifecycle program and list its three biggest gaps"))

        let original = MissionLinks.drafter
        defer { MissionLinks.drafter = original }
        var drafts: [(String, String)] = []
        MissionLinks.drafter = { drafts.append(($0, $1)) }
        let team = model(defaults(), try store())
        team.draftFirstTask("echo")
        team.draftFirstTask("nova")   // no first task: nothing drafted
        XCTAssertEqual(drafts.count, 1)
        XCTAssertTrue(drafts[0].0.contains("Echo"))
        XCTAssertTrue(drafts[0].0.contains("Rewrite my one-line product description three ways"))
        XCTAssertTrue(team.done(.firstTask))
    }

    func testBundledResourcesCarryFirstTasks() {
        let bundled = TeamSetupData.bundled()
        XCTAssertEqual(bundled, shippedData, "the app reads first-tasks.json and questions.json from its bundled resources")
    }

    func testNoUserVisibleStringSaysMCP() throws {
        for text in TeamSetup.allCopy(data: shippedData) {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("mcp"), text)
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CommandCentre/OnboardingTeamSteps.swift")
        for file in [source, integration.appendingPathComponent("context/first-tasks.json")] {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("MCP"), file.lastPathComponent)
        }
    }
}
