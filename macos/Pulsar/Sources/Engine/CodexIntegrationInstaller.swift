import Foundation

/// Installs Pulsar's bundled Codex plugin from the app's Settings screen.
///
/// The plugin is copied out of the app bundle first so an app update cannot
/// invalidate Codex's marketplace source. Codex's own CLI then performs the
/// marketplace and plugin registration, keeping its config/cache format under
/// Codex's control instead of teaching Pulsar to edit `~/.codex/config.toml`.
struct CodexIntegrationInstaller {
    struct InstallResult {
        let pluginPath: String
        let codexExecutable: String
    }

    struct UninstallResult {
        let pluginRemoved: Bool
        let marketplaceRemoved: Bool
        let payloadRemoved: Bool
    }

    enum InstallError: LocalizedError {
        case codexNotFound(String)
        case bundlePayloadMissing(String)
        case foreignInstall(String)
        case fileCopyFailed(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .codexNotFound(let message),
                 .bundlePayloadMissing(let message),
                 .foreignInstall(let message),
                 .fileCopyFailed(let message),
                 .commandFailed(let message):
                return message
            }
        }
    }

    private static let marketplaceName = "pulsar-local"
    private static let pluginSelector = "pulsar@pulsar-local"

    let homeDirectory: URL
    let payloadDirectory: URL?
    let codexExecutableOverride: URL?

    init(homeDirectory: URL? = nil,
         payloadDirectory: URL? = nil,
         codexExecutable: URL? = nil) {
        self.homeDirectory = homeDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser
        self.payloadDirectory = payloadDirectory
            ?? Bundle.main.resourceURL?
                .appendingPathComponent("codex-integration", isDirectory: true)
        self.codexExecutableOverride = codexExecutable
    }

    private var installedPayloadDirectory: URL {
        homeDirectory
            .appendingPathComponent(".pulsar/integrations/codex/pulsar", isDirectory: true)
    }

    @discardableResult
    func install() throws -> InstallResult {
        var eventOK = false
        defer { LocalEvents.shared.record("install.result", surface: "codex", props: ["ok": eventOK]) }
        guard let payloadDirectory,
              FileManager.default.fileExists(atPath: payloadDirectory.path) else {
            throw InstallError.bundlePayloadMissing(
                "Pulsar's Codex integration files are missing from the app bundle. "
                + "Reinstall Pulsar and try again.")
        }

        let codex = try findCodexExecutable()
        try installPayload(from: payloadDirectory, to: installedPayloadDirectory)

        // Re-point an older/manual `pulsar-local` marketplace at the stable
        // app-managed payload. `marketplace add` is otherwise idempotent and
        // would keep its old checkout path forever.
        let marketplaces = try runCodex(codex, arguments: [
            "plugin", "marketplace", "list",
        ])
        if marketplaceIsConfigured(in: marketplaces) {
            if Self.isInstalled(homeDirectory: homeDirectory) {
                _ = try runCodex(codex, arguments: [
                    "plugin", "remove", Self.pluginSelector, "--json",
                ])
            }
            _ = try runCodex(codex, arguments: [
                "plugin", "marketplace", "remove", Self.marketplaceName, "--json",
            ])
        }

        _ = try runCodex(codex, arguments: [
            "plugin", "marketplace", "add", installedPayloadDirectory.path, "--json",
        ])
        _ = try runCodex(codex, arguments: [
            "plugin", "add", Self.pluginSelector, "--json",
        ])

        eventOK = true
        return InstallResult(pluginPath: installedPayloadDirectory.path,
                             codexExecutable: codex.path)
    }

    @discardableResult
    func uninstall() throws -> UninstallResult {
        let codex = try findCodexExecutable()

        var pluginRemoved = false
        if Self.isInstalled(homeDirectory: homeDirectory) {
            _ = try runCodex(codex, arguments: [
                "plugin", "remove", Self.pluginSelector, "--json",
            ])
            pluginRemoved = true
        }

        let marketplaceList = try runCodex(codex, arguments: [
            "plugin", "marketplace", "list",
        ])
        var marketplaceRemoved = false
        if marketplaceIsConfigured(in: marketplaceList) {
            _ = try runCodex(codex, arguments: [
                "plugin", "marketplace", "remove", Self.marketplaceName, "--json",
            ])
            marketplaceRemoved = true
        }

        var payloadRemoved = false
        let fm = FileManager.default
        if fm.fileExists(atPath: installedPayloadDirectory.path) {
            guard isPulsarPayload(installedPayloadDirectory) else {
                throw InstallError.foreignInstall(
                    "Pulsar won't remove \(installedPayloadDirectory.path) because it "
                    + "doesn't contain Pulsar's plugin manifest.")
            }
            do {
                try fm.removeItem(at: installedPayloadDirectory)
                payloadRemoved = true
            } catch {
                throw InstallError.fileCopyFailed(
                    "Couldn't remove Pulsar's Codex files: \(error.localizedDescription)")
            }
        }

        return UninstallResult(pluginRemoved: pluginRemoved,
                               marketplaceRemoved: marketplaceRemoved,
                               payloadRemoved: payloadRemoved)
    }

    private func marketplaceIsConfigured(in listing: String) -> Bool {
        listing.split(whereSeparator: \.isNewline).contains { line in
            line.split(whereSeparator: \.isWhitespace).first
                == Substring(Self.marketplaceName)
        }
    }

    static func isInstalled(homeDirectory: URL? = nil) -> Bool {
        let home = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        guard let resourceRoot = Bundle.main.resourceURL?
                .appendingPathComponent("codex-integration", isDirectory: true),
              let expectedVersion = pluginVersion(at: resourceRoot) else { return false }
        let cacheRoot = home
            .appendingPathComponent(".codex/plugins/cache/pulsar-local/pulsar", isDirectory: true)
        let fm = FileManager.default
        let version = cacheRoot.appendingPathComponent(expectedVersion, isDirectory: true)
        let required = [
            ".codex-plugin/plugin.json", "hooks/hooks.json",
            "skills/pulsar/SKILL.md", "skills/pulsar-team/SKILL.md",
            "skills/pulsar-delegation/SKILL.md", "skills/pulsar-delegation/policy.json",
            "skills/pulsar-team/scripts/drone-liveness.sh",
            "scripts/runtime-python.sh", "scripts/session-ref.sh",
        ]
        return required.allSatisfy {
            fm.fileExists(atPath: version.appendingPathComponent($0).path)
        }
    }

    private static func pluginVersion(at root: URL) -> String? {
        let manifest = root.appendingPathComponent(".codex-plugin/plugin.json")
        guard let data = try? Data(contentsOf: manifest),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["version"] as? String
    }

    private func installPayload(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(
            ".pulsar-install-\(UUID().uuidString)", isDirectory: true)

        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: temporary)

            guard isPulsarPayload(temporary) else {
                throw InstallError.bundlePayloadMissing(
                    "Pulsar's bundled Codex plugin is incomplete. Reinstall Pulsar and try again.")
            }

            if fm.fileExists(atPath: destination.path) {
                guard isPulsarPayload(destination) else {
                    throw InstallError.foreignInstall(
                        "Pulsar won't overwrite \(destination.path) because it isn't a "
                        + "Pulsar-managed plugin directory.")
                }
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: temporary, to: destination)

            let scripts = destination.appendingPathComponent("scripts", isDirectory: true)
            if let names = try? fm.contentsOfDirectory(atPath: scripts.path) {
                for name in names where name.hasSuffix(".sh") {
                    try fm.setAttributes([.posixPermissions: 0o755],
                                         ofItemAtPath: scripts.appendingPathComponent(name).path)
                }
            }
        } catch let error as InstallError {
            try? fm.removeItem(at: temporary)
            throw error
        } catch {
            try? fm.removeItem(at: temporary)
            throw InstallError.fileCopyFailed(
                "Couldn't install Pulsar's Codex files: \(error.localizedDescription)")
        }
    }

    private func isPulsarPayload(_ directory: URL) -> Bool {
        let manifests = [
            directory.appendingPathComponent("plugin.json"),
            directory.appendingPathComponent(".codex-plugin/plugin.json"),
        ]
        return manifests.contains { manifest in
            guard let body = try? String(contentsOf: manifest, encoding: .utf8) else {
                return false
            }
            return body.contains("\"name\": \"pulsar\"")
        }
    }

    private func findCodexExecutable() throws -> URL {
        if let override = codexExecutableOverride,
           FileManager.default.isExecutableFile(atPath: override.path) {
            return override
        }

        var candidates: [URL] = []
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map {
                URL(fileURLWithPath: String($0), isDirectory: true)
                    .appendingPathComponent("codex")
            }
        }
        candidates += [
            homeDirectory.appendingPathComponent(".local/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex"),
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/Applications/ChatGPT.app/Contents/Resources/codex"),
            URL(fileURLWithPath: "/Applications/Codex.app/Contents/Resources/codex"),
        ]

        if let match = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }) {
            return match
        }

        throw InstallError.codexNotFound(
            "Codex wasn't found. Install or update the Codex desktop app, then retry.")
    }

    private func runCodex(_ executable: URL, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        // One combined pipe is intentionally drained before waitUntilExit. Some
        // Codex commands can print more than a pipe buffer; waiting first would
        // deadlock the app while Codex waits for Pulsar to read its output.
        let combined = Pipe()
        process.standardOutput = combined
        process.standardError = combined

        do {
            try process.run()
        } catch {
            throw InstallError.commandFailed(
                "Couldn't run Codex: \(error.localizedDescription)")
        }

        let outputData = combined.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: outputData, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw InstallError.commandFailed(
                detail.isEmpty
                    ? "Codex couldn't install Pulsar (exit \(process.terminationStatus))."
                    : "Codex couldn't install Pulsar: \(detail)")
        }

        return output
    }
}
