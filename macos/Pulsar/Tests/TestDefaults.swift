import Foundation
import XCTest
@testable import Pulsar

typealias TestDefaults = MemoryDefaults

final class TestDefaultsRuleTests: XCTestCase {
    func testNoTestOpensARealPreferenceStore() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let sources = tests.deletingLastPathComponent().appendingPathComponent("Sources")
        let files = [tests, sources].flatMap { (FileManager.default.enumerator(at: $0, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? [] }
        XCTAssertGreaterThan(files.count, 100)
        for file in files where file.pathExtension == "swift" && !["TestDefaults.swift", "MemoryDefaults.swift"].contains(file.lastPathComponent) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for real in ["UserDefaults(" + "suiteName:", ".init(" + "suiteName:", "addSuite(" + "named"] { XCTAssertFalse(text.contains(real), file.lastPathComponent) }
        }
    }
    func testItBehavesLikeSettingsAndLeavesNothingBehind() {
        let name = "PulsarTests.memory." + UUID().uuidString, store = TestDefaults.suite(name)!
        store.set(true, forKey: "flag"); store.set([1, 2], forKey: "list"); store.set(Data([7]), forKey: "data")
        let again = TestDefaults.suite(name)!
        XCTAssertTrue(again.bool(forKey: "flag")); XCTAssertEqual(again.array(forKey: "list") as? [Int], [1, 2]); XCTAssertEqual(again.data(forKey: "data"), Data([7]))
        again.removeObject(forKey: "flag"); XCTAssertNil(store.object(forKey: "flag"))
        store.removePersistentDomain(forName: name); XCTAssertNil(again.data(forKey: "data"))
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(name).plist")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
