import Foundation
import PackagePlugin

@main
struct SourcePolicyPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard target.name == "Pulsar" else { return [] }
        let root = context.package.directoryURL.appendingPathComponent("Sources")
        var violations: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
        for case let url as URL in files where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            violations += SourcePolicy.violations(source, filename: url.lastPathComponent)
        }
        for violation in violations { Diagnostics.error(violation) }
        if !violations.isEmpty { throw PolicyFailure() }
        return []
    }
    struct PolicyFailure: Error {}
}
