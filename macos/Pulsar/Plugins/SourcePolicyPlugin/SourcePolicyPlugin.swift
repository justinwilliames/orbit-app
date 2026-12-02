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
        return [.prebuildCommand(
            displayName: "Stamp diagnostic build commit",
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"commit=$(/usr/bin/git -C "$1" rev-parse --verify HEAD 2>/dev/null) || commit=unknown; printf 'enum PulsarBuild { static let commit = "%s" }\n' "$commit" > "$2/BuildCommit.next"; if ! /usr/bin/cmp -s "$2/BuildCommit.next" "$2/BuildCommit.swift"; then /bin/mv "$2/BuildCommit.next" "$2/BuildCommit.swift"; else /bin/rm "$2/BuildCommit.next"; fi"#, "build-commit", context.package.directoryURL.path, context.pluginWorkDirectoryURL.path],
            outputFilesDirectory: context.pluginWorkDirectoryURL)]
    }
    struct PolicyFailure: Error {}
}
