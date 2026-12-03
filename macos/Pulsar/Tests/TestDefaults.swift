import Foundation
import XCTest

/// Settings for tests, in memory only. A `UserDefaults` made from a suite name opens a store in the
/// Mac's own preferences service and leaves a file behind; on 3 Dec 2026 thousands of them stopped
/// every app on the machine from saving settings. Tests must use this instead.
final class TestDefaults: UserDefaults {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stores: [String: TestDefaults] = [:]
    private let guardLock = NSRecursiveLock()
    private var values: [String: Any] = [:]

    /// The same name gives the same store, as a relaunch would.
    static func suite(_ name: String) -> UserDefaults? {
        lock.lock(); defer { lock.unlock() }
        if let store = stores[name] { return store }
        let store = TestDefaults(suiteName: nil)!
        stores[name] = store
        return store
    }
    private func read(_ key: String) -> Any? { guardLock.lock(); defer { guardLock.unlock() }; return values[key] }
    private func write(_ value: Any?, _ key: String) {
        willChangeValue(forKey: key)
        guardLock.lock(); values[key] = value; guardLock.unlock()
        didChangeValue(forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }
    override func object(forKey key: String) -> Any? { read(key) }
    override func value(forKey key: String) -> Any? { read(key) }
    override func set(_ value: Any?, forKey key: String) { write(value, key) }
    override func setValue(_ value: Any?, forKey key: String) { write(value, key) }
    override func set(_ value: Bool, forKey key: String) { write(value, key) }
    override func set(_ value: Int, forKey key: String) { write(value, key) }
    override func set(_ value: Double, forKey key: String) { write(value, key) }
    override func set(_ value: Float, forKey key: String) { write(value, key) }
    override func set(_ value: URL?, forKey key: String) { write(value, key) }
    override func removeObject(forKey key: String) { write(nil, key) }
    override func string(forKey key: String) -> String? { read(key) as? String ?? (read(key) as? NSNumber)?.stringValue }
    override func data(forKey key: String) -> Data? { read(key) as? Data }
    override func array(forKey key: String) -> [Any]? { read(key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { read(key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { read(key) as? [String: Any] }
    override func url(forKey key: String) -> URL? { read(key) as? URL }
    override func bool(forKey key: String) -> Bool { (read(key) as? NSNumber)?.boolValue ?? (read(key) as? NSString)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (read(key) as? NSNumber)?.intValue ?? (read(key) as? NSString)?.integerValue ?? 0 }
    override func double(forKey key: String) -> Double { (read(key) as? NSNumber)?.doubleValue ?? (read(key) as? NSString)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { Float(double(forKey: key)) }
    override func register(defaults: [String: Any]) {
        guardLock.lock(); values.merge(defaults) { old, _ in old }; guardLock.unlock()
    }
    override func dictionaryRepresentation() -> [String: Any] { guardLock.lock(); defer { guardLock.unlock() }; return values }
    override func persistentDomain(forName name: String) -> [String: Any]? { dictionaryRepresentation() }
    override func setPersistentDomain(_ domain: [String: Any], forName name: String) { guardLock.lock(); values = domain; guardLock.unlock() }
    override func removePersistentDomain(forName name: String) { guardLock.lock(); values = [:]; guardLock.unlock() }
    @discardableResult override func synchronize() -> Bool { true }
}

final class TestDefaultsRuleTests: XCTestCase {
    func testNoTestOpensARealPreferenceStore() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" && file.lastPathComponent != "TestDefaults.swift" {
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
