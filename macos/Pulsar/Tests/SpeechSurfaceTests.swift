import XCTest
@testable import Pulsar

final class SpeechSurfaceTests: XCTestCase {
    func testSurfaceAcrossAllWindowAndApplicationStates() {
        for key in [false, true] {
            for active in [false, true] {
                for visible in [false, true] {
                    XCTAssertEqual(SpeechSurface.current(windowIsKey: key, appIsActive: active, windowVisible: visible),
                                   key && active && visible ? .strip : .floatingHead,
                                   "key=\(key), active=\(active), visible=\(visible)")
                }
            }
        }
    }

    func testMidLineHandoffInBothDirections() {
        for current in [SpeechSurface.strip, .floatingHead] {
            for next in [SpeechSurface.strip, .floatingHead] {
                XCTAssertEqual(current.handoff(to: next, isPlaying: true), current == next ? nil : next)
                XCTAssertNil(current.handoff(to: next, isPlaying: false))
            }
        }
    }
}
