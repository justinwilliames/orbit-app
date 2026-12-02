import XCTest
@testable import Pulsar

final class StackedMapTests: XCTestCase {
    private func jobs(_ agents: Int, own: Int = 0) -> [StackedMapLayout.Job] {
        let count = max(1, min(5, agents / 4 + 1))
        let ids = (0..<agents).map { "a\($0)" }
        return (own > 0 ? [.init(id: "pulsar", agents: (0..<own).map { "o\($0)" }, headless: true)] : [])
            + (0..<count).map { j in .init(id: "j\(j)", agents: ids.enumerated().filter { $0.offset % count == j }.map(\.element)) }
    }
    func testNothingOverlapsOrLeavesThePanelAtAnyWidthOrCount() {
        for width in stride(from: 360.0, through: 800, by: 1) {
            for height in [300.0, 486, 820] {
                for agents in [0, 1, 4, 7, 15, 25] {
                    for own in [0, 3, 9] {
                        let layout = StackedMapLayout.make(jobs: jobs(agents, own: own), size: CGSize(width: width, height: height))
                        let solids = layout.solids
                        XCTAssertEqual(layout.pulsar.midX, width / 2, accuracy: 0.01)
                        for (i, rect) in solids.enumerated() {
                            guard rect.minX >= 8, rect.maxX <= width - 8, rect.minY >= -0.01, rect.maxY <= layout.size.height + 0.01 else {
                                return XCTFail("Outside: \(rect) at \(width)x\(height), \(agents)+\(own)")
                            }
                            for other in solids.dropFirst(i + 1) where rect.insetBy(dx: 0.5, dy: 0.5).intersects(other.insetBy(dx: 0.5, dy: 0.5)) {
                                return XCTFail("Overlap: \(rect) \(other) at \(width)x\(height), \(agents)+\(own)")
                            }
                        }
                        // Every agent is drawn or counted.
                        XCTAssertEqual(layout.blocks.reduce(0) { $0 + $1.cells.count + $1.hidden }, agents + own)
                        // Side lines never run through a box, face or label.
                        for block in layout.blocks where !block.job.headless {
                            let lane = block.gutter.boundingBoxOfPath
                            XCTAssertTrue(lane.minX >= 0 && lane.maxX <= width)
                            let x = lane.minX < width / 2 - 30 ? lane.minX : lane.maxX
                            XCTAssertFalse(solids.contains { $0.minX < x && $0.maxX > x })
                        }
                    }
                }
            }
        }
    }
    func testLayoutIsCheapAndOnlyRecomputedOnChange() {
        let cache = StackedMapView.Cache(), set = jobs(25, own: 3)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<1000 { _ = StackedMapLayout.make(jobs: set, size: CGSize(width: 423, height: 486)) }
        let each = (ProcessInfo.processInfo.systemUptime - start)
        print("STACKED_LAYOUT ms=\(each)")
        XCTAssertLessThan(each, 5, "milliseconds per layout, debug build")
        for _ in 0..<50 { _ = cache.layout(set, CGSize(width: 423, height: 486)) }
        XCTAssertEqual(cache.computations, 1)
        _ = cache.layout(set, CGSize(width: 424, height: 486)); XCTAssertEqual(cache.computations, 2)
    }
    func testSeatIsTheCentreAndNestedAgentsJoinTheirJob() {
        let now = Date()
        func row(_ id: String, _ parent: String? = nil) -> LiveSession {
            var row = LiveSession(id: id, title: id, startedAt: now, lastActivityAt: now); row.parentId = parent; return row
        }
        let jobs = StackedMapLayout.jobs([row("seat"), row("seat/agent-1", "seat"), row("job"), row("job/agent-1", "job"), row("job/agent-2", "job/agent-1")]) { $0.id == "seat" }
        XCTAssertEqual(jobs, [.init(id: LiveMapGraph.centreID, agents: ["seat/agent-1"], headless: true), .init(id: "job", agents: ["job/agent-1", "job/agent-2"])])
    }
}
