import XCTest
@testable import Pulsar

final class CommandCentrePolishTests: XCTestCase {
    func testNeedsBadgeAndWorkloadShareSessionSelection() {
        let now = Date().timeIntervalSince1970 * 1000
        func node(_ id: String, state: AgentNode.State, age: Double = 0, proposals: [Proposal] = [], prs: [PR] = []) -> AgentNode {
            AgentNode(id: id, title: id, depth: 0, role: .program, region: nil,
                      state: state, detail: "Choose an approach", openPRs: prs.count,
                      prs: prs, proposals: proposals, lastActivityAt: now - age, children: [])
        }
        let asking = node("local_asking", state: .waiting,
                          proposals: [Proposal(id: "proposal", title: "Suggested work", createdAt: now)])
        let review = node("local_review", state: .done, prs: [PR(number: 1, url: nil, state: "OPEN")])
        let quiet = node("local_quiet", state: .waiting, age: 4 * 24 * 60 * 60 * 1000)
        let moving = node("local_moving", state: .running, prs: [PR(number: 2, url: nil, state: "OPEN")])
        let olderRun = node("local_older", state: .waiting)
        var latest = asking
        latest.olderRuns = [olderRun]
        let snapshot = AgentMapSnapshot(sections: [AgentSection(id: "work", name: "Work", roots: [latest, review, quiet, moving])],
                                        workloadNodes: [asking, review, quiet, moving, olderRun])

        XCTAssertEqual(snapshot.needs.count, 3)
        XCTAssertEqual(snapshot.quietNeeds.count, 1)
        let waitingCards = snapshot.needsSessions()
        XCTAssertEqual(Set(waitingCards.map(\.id)), ["local_asking", "local_review"])
        XCTAssertEqual(snapshot.needsSessionCount, waitingCards.count)
    }

    func testSourceResolvesSnapshotTitlesAndOlderRuns() {
        let older = AgentNode(id: "local_older", title: "Earlier run", depth: 0, role: .program, region: nil,
                              state: .idle, detail: "", openPRs: 0, lastActivityAt: 0, children: [])
        let node = AgentNode(id: "local_current", title: "Current run", depth: 0, role: .program, region: nil,
                             state: .idle, detail: "", openPRs: 0, lastActivityAt: 0, olderRuns: [older], children: [])
        let snapshot = AgentMapSnapshot(sections: [AgentSection(id: "work", name: "📁 Work", roots: [node])])
        XCTAssertEqual(snapshot.source(for: "current")?.title, "Current run")
        XCTAssertEqual(snapshot.source(for: "local_older")?.title, "Earlier run")
        XCTAssertEqual(snapshot.source(for: "older")?.section, "📁 Work")
        XCTAssertNil(snapshot.source(for: "local_missing"))
    }
}
