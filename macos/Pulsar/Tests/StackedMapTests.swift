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
        for width in stride(from: 360.0, through: 1512, by: 3) {
            for height in [300.0, 486, 860] {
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
                        // Lines never cross a box, a face or a label that is not their own end.
                        if width >= 684 {
                            for block in layout.blocks where !block.job.headless {
                                var points: [CGPoint] = [], last = CGPoint.zero
                                block.gutter.applyWithBlock { e in
                                    let p = e.pointee.points
                                    func add(_ f: (CGFloat) -> CGPoint) { for k in 1...24 { points.append(f(CGFloat(k) / 24)) } }
                                    let from = last
                                    switch e.pointee.type {
                                    case .moveToPoint: last = p[0]
                                    case .addLineToPoint: let to = p[0]; add { t in CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) }; last = to
                                    case .addQuadCurveToPoint: let c = p[0], to = p[1]; add { t in let u = 1 - t; return CGPoint(x: u*u*from.x + 2*u*t*c.x + t*t*to.x, y: u*u*from.y + 2*u*t*c.y + t*t*to.y) }; last = to
                                    case .addCurveToPoint: let a = p[0], b = p[1], to = p[2]; add { t in let u = 1 - t; return CGPoint(x: u*u*u*from.x + 3*u*u*t*a.x + 3*u*t*t*b.x + t*t*t*to.x, y: u*u*u*from.y + 3*u*u*t*a.y + 3*u*t*t*b.y + t*t*t*to.y) }; last = to
                                    default: break
                                    }
                                }
                                for rect in solids where rect != block.box && rect != layout.pulsar {
                                    if points.contains(where: { rect.insetBy(dx: 2, dy: 2).contains($0) }) { return XCTFail("Line through \(rect) at \(width)x\(height), \(agents)+\(own)") }
                                }
                            }
                        }
                        // Side lines never run through a box, face or label.
                        for block in layout.blocks where !block.job.headless && width < 684 {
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

    func testLabelsSitUnderTheirOwnFace() {
        for width in [423.0, 760, 1512] {
            for block in StackedMapLayout.make(jobs: jobs(7), size: CGSize(width: width, height: 700)).blocks {
                for cell in block.cells { XCTAssertEqual(cell.face.midX, cell.frame.midX, accuracy: 0.01); XCTAssertEqual(cell.face.minY, cell.frame.minY, accuracy: 2.01) }
            }
        }
    }
}
