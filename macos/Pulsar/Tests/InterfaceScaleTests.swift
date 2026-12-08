import Combine
import SwiftUI
import XCTest
@testable import Pulsar

final class InterfaceScaleTests: XCTestCase {
    private var suite = ""
    override func setUp() { suite = "PulsarTests.interfaceScale." + UUID().uuidString }
    override func tearDown() { TestDefaults.suite(suite)?.removePersistentDomain(forName: suite) }

    func testAllowedValuesRunFromSeventyToOneTenInFivePercentSteps() {
        XCTAssertEqual(InterfaceScale.allowedValues,
                       [0.70, 0.75, 0.80, 0.85, 0.90, 0.95, 1.00, 1.05, 1.10])
        XCTAssertEqual(InterfaceScale.preferenceKey, "interface.scale")
        XCTAssertEqual(InterfaceScale.defaultValue, 1.0)
    }

    func testClampSnapsToStepsAndBounds() {
        XCTAssertEqual(InterfaceScale.clamp(0.5), 0.70)
        XCTAssertEqual(InterfaceScale.clamp(2.0), 1.10)
        XCTAssertEqual(InterfaceScale.clamp(0.83), 0.85)
        XCTAssertEqual(InterfaceScale.clamp(0.82), 0.80)
        XCTAssertEqual(InterfaceScale.clamp(0.7 + 0.05 * 3), 0.85)
        XCTAssertEqual(InterfaceScale.clamp(.nan), 1.0)
        XCTAssertEqual(InterfaceScale.clamp(.infinity), 1.0)
        for value in InterfaceScale.allowedValues { XCTAssertEqual(InterfaceScale.clamp(value), value) }
    }

    func testPercentLabels() {
        XCTAssertEqual(InterfaceScale.percentLabel(1.0), "100%")
        XCTAssertEqual(InterfaceScale.percentLabel(0.75), "75%")
        XCTAssertEqual(InterfaceScale.percentLabel(1.1), "110%")
        XCTAssertEqual(InterfaceScale.percentLabel(0.7), "70%")
    }

    func testScaledRoundsToHalfPoints() {
        XCTAssertEqual(InterfaceScale.scaled(13, by: 1.0), 13)
        XCTAssertEqual(InterfaceScale.scaled(13, by: 0.75), 10)     // 9.75 -> 10
        XCTAssertEqual(InterfaceScale.scaled(12, by: 0.70), 8.5)    // 8.4 -> 8.5
        XCTAssertEqual(InterfaceScale.scaled(20, by: 1.10), 22)
        XCTAssertEqual(InterfaceScale.scaled(10, by: 3.0), 11, "scale is clamped before use")
    }

    func testStoreDefaultsToOneAndPersistsClampedValues() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let store = InterfaceScaleStore(defaults: defaults)
        XCTAssertEqual(store.scale, 1.0)
        store.scale = 0.75
        XCTAssertEqual(defaults.double(forKey: InterfaceScale.preferenceKey), 0.75)
        XCTAssertEqual(InterfaceScaleStore(defaults: defaults).scale, 0.75)
        store.scale = 0.3
        XCTAssertEqual(store.scale, 0.70)
        XCTAssertEqual(defaults.double(forKey: InterfaceScale.preferenceKey), 0.70)
        store.scale = 0.92
        XCTAssertEqual(store.scale, 0.90)
        XCTAssertEqual(store.scaled(20), 18)
        store.reset()
        XCTAssertEqual(InterfaceScaleStore(defaults: defaults).scale, 1.0)
    }

    func testStoreClampsABadStoredValue() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set(5.0, forKey: InterfaceScale.preferenceKey)
        XCTAssertEqual(InterfaceScaleStore(defaults: defaults).scale, 1.10)
        defaults.set("big", forKey: InterfaceScale.preferenceKey)
        XCTAssertEqual(InterfaceScaleStore(defaults: defaults).scale, 1.0)
    }

    func testStorePublishesChanges() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let store = InterfaceScaleStore(defaults: defaults)
        var seen: [Double] = []
        let token = store.$scale.sink { seen.append($0) }
        store.scale = 0.8
        store.scale = 1.05
        token.cancel()
        XCTAssertEqual(seen.first, 1.0)
        XCTAssertTrue(seen.contains(0.8))
        XCTAssertEqual(seen.last, 1.05)
    }

    func testEnvironmentValueDefaultsToOneAndClamps() {
        var env = EnvironmentValues()
        XCTAssertEqual(env.interfaceScale, 1.0)
        XCTAssertEqual(env.scaled(16), 16)
        env.interfaceScale = 0.75
        XCTAssertEqual(env.scaled(16), 12)
        env.interfaceScale = 0.1
        XCTAssertEqual(env.interfaceScale, 0.70)
    }
}
