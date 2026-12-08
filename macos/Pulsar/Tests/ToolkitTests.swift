import Foundation

// Toolkit and connector tests, run by scripts/test-toolkits-swift.sh.
// Every test uses an in-memory key store and a recording command runner: no
// real Keychain, no real `claude` or `codex`, no live service.

final class StubKeychain: ConnectorSecretStore {
    var items: [String: String] = [:]
    func contains(service: String, account: String) -> Bool { items["\(service)/\(account)"] != nil }
    func save(service: String, account: String, value: String) throws { items["\(service)/\(account)"] = value }
    func remove(service: String, account: String) throws { items["\(service)/\(account)"] = nil }
}

final class RecordingRunner: ToolkitCommandRunner {
    var calls: [(String, [String])] = []
    var output = ""
    func run(_ executable: URL, _ args: [String], home: URL) -> (status: Int32, output: String) {
        calls.append((executable.lastPathComponent, args))
        return (0, output)
    }
}

var passed = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    guard condition() else { print("FAIL (line \(line)): \(message)"); exit(1) }
    passed += 1
}

@main
enum ToolkitTestMain {
    static func main() {
        let repo = URL(fileURLWithPath: CommandLine.arguments[1])
        let shipped = repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration/toolkits")
        let catalog = try! ToolkitCatalog.load(from: shipped)
        let service = catalog.keychainService

        // The shipped declarations: one Iris toolkit, every connector renders a row.
        check(catalog.toolkits.map(\.drone) == ["iris"], "Iris has the first toolkit")
        let store = StubKeychain()
        let model = ConnectorsModel(catalog: catalog, store: store)
        let rows = model.rows()
        check(rows.count == catalog.connectors.count && rows.count >= 10, "every declared connector renders a row")
        let braze = rows.first { $0.id == "braze" }!
        check(braze.fields.map(\.key) == ["braze_api_key", "braze_rest_endpoint"], "Braze row shows key and endpoint")
        check(braze.fields[0].secret && !braze.fields[1].secret, "the key is masked, the endpoint is not")
        check(!braze.connected && !braze.hasAnySaved, "nothing saved means not connected")

        // Save, load and remove go through the key store.
        try! model.save("braze", values: ["braze_api_key": "  sk-braze-123  ", "braze_rest_endpoint": ""])
        check(store.items["\(service)/braze.braze_api_key"] == "sk-braze-123", "the key is saved, trimmed, under connector.field")
        check(store.items["\(service)/braze.braze_rest_endpoint"] == nil, "a blank field saves nothing")
        check(model.rows().first { $0.id == "braze" }!.fields[0].isSaved, "the row shows the key as saved")
        try! model.save("braze", values: ["braze_rest_endpoint": "https://rest.example.test"])
        check(model.rows().first { $0.id == "braze" }!.connected, "key plus endpoint is connected")
        try! model.save("braze", values: [:])
        check(store.items["\(service)/braze.braze_api_key"] == "sk-braze-123", "saving blanks keeps the saved key")
        try! model.remove("braze")
        check(store.items.isEmpty, "remove deletes every field")
        check(!model.rows().first { $0.id == "braze" }!.hasAnySaved, "the row shows nothing saved after remove")
        check(!String(describing: model.rows()).contains("sk-braze-123"), "rows never carry a value")

        // The live Keychain store rejects values it could not pass safely, before running anything.
        let refusing = KeychainSecretStore(securityPath: "/nonexistent/security")
        for bad in ["a\"b", "a\\b", "a\nb"] {
            do { try refusing.save(service: service, account: "x.y", value: bad); check(false, "bad value accepted") }
            catch { check(error as? ConnectorStoreError == .invalidValue("x.y"), "bad value refused") }
        }

        // Registration: remove then add for each toolkit, in Claude Code and Codex, with no key in any argument.
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("toolkit-home-\(UUID().uuidString)")
        try! model.save("braze", values: ["braze_api_key": "sk-never-in-args"])
        let runner = RecordingRunner()
        var registrar = ToolkitRegistrar(catalog: catalog, node: URL(fileURLWithPath: "/App/engine/bin/node"),
                                         proxy: shipped.appendingPathComponent("toolkit-proxy.mjs"), home: home,
                                         claude: URL(fileURLWithPath: "/bin/claude"), codex: URL(fileURLWithPath: "/bin/codex"))
        registrar.runner = runner
        let lines = registrar.register()
        check(runner.calls.count == 4, "remove and add for Claude and for Codex")
        check(runner.calls[0] == ("claude", ["mcp", "remove", "--scope", "user", "orbit-lifecycle"]), "Claude: stale entry removed first")
        check(runner.calls[1].0 == "claude" && runner.calls[1].1 == ["mcp", "add", "--scope", "user", "orbit-lifecycle", "--", "/App/engine/bin/node", shipped.appendingPathComponent("toolkit-proxy.mjs").path, "--toolkit", "lifecycle"], "Claude: the proxy is registered for the toolkit")
        check(runner.calls[3].0 == "codex" && runner.calls[3].1.prefix(3) == ["mcp", "add", "orbit-lifecycle"], "Codex: registered too")
        check(!runner.calls.flatMap(\.1).joined(separator: " ").contains("sk-never-in-args"), "no key in any registration argument")
        check(lines == ["Lifecycle tools are ready in Claude Code.", "Lifecycle tools are ready in Codex."], "plain result lines")
        runner.calls = []
        registrar.unregister()
        check(runner.calls.map(\.1) == [["mcp", "remove", "--scope", "user", "orbit-lifecycle"], ["mcp", "remove", "orbit-lifecycle"]], "unregister removes from both")
        var noCodex = registrar
        noCodex = ToolkitRegistrar(catalog: catalog, node: registrar.node, proxy: registrar.proxy, home: home, claude: registrar.claude, codex: nil, runner: runner)
        runner.calls = []
        noCodex.register()
        check(runner.calls.allSatisfy { $0.0 == "claude" }, "Codex is skipped when it isn't installed")

        // Probe: the Test button runs the proxy's probe and reads only its verdict.
        runner.calls = []
        runner.output = "noise\n{\"ok\":true,\"status\":\"ok\",\"detail\":\"fine\"}\n"
        let verdict = registrar.probe(catalog.connectors.first { $0.id == "braze" }!, toolkit: catalog.toolkits[0])
        check(verdict == ConnectorProbeResult(ok: true, status: "ok") && verdict.message == "Connected.", "probe verdict parsed")
        check(runner.calls[0].1 == [registrar.proxy.path, "--toolkit", "lifecycle", "--probe", "braze"], "probe runs through the proxy")
        check(ConnectorProbeResult.parse("{\"ok\":false,\"status\":\"needs_setup\"}").message.contains("Missing"), "needs_setup message")
        check(ConnectorProbeResult.parse("garbage").status == "unknown", "unreadable output is unknown, not ok")

        // A second toolkit for another drone is a data change only: its connector
        // renders a row and it registers with no new code.
        let fake = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("toolkit-fake-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        try! """
        {"toolkits":[{"id":"warehouse","title":"Warehouse","drone":"voyager","pack":"voyager","server":"orbit-warehouse",
         "connectors":["fakewarehouse"],"tools":["fake_read"],"briefLine":"Warehouse toolkit."}]}
        """.write(to: fake.appendingPathComponent("toolkits.json"), atomically: true, encoding: .utf8)
        try! """
        {"keychainService":"Orbit Connectors","connectors":[{"id":"fakewarehouse","name":"Fake Warehouse","drones":["voyager"],
         "fields":[{"key":"token","label":"Token","env":"FAKE_TOKEN","secret":true,"required":true}],"test":null}]}
        """.write(to: fake.appendingPathComponent("connectors.json"), atomically: true, encoding: .utf8)
        let fakeCatalog = try! ToolkitCatalog.load(from: fake)
        let fakeRows = ConnectorsModel(catalog: fakeCatalog, store: StubKeychain()).rows()
        check(fakeRows.map(\.name) == ["Fake Warehouse"] && fakeRows[0].fields[0].secret && !fakeRows[0].testable, "a declared connector renders a row")
        let fakeRunner = RecordingRunner()
        let fakeRegistrar = ToolkitRegistrar(catalog: fakeCatalog, node: registrar.node, proxy: registrar.proxy, home: home,
                                             claude: registrar.claude, codex: nil, runner: fakeRunner)
        fakeRegistrar.register()
        check(fakeRunner.calls.last!.1.suffix(2) == ["--toolkit", "warehouse"] && fakeRunner.calls.last!.1.contains("orbit-warehouse"), "the second toolkit registers its own server")
        try? FileManager.default.removeItem(at: fake)

        print("Toolkit Swift checks passed: \(passed).")
    }
}
