import AppKit
import SwiftUI

@MainActor
final class RoutingProviders: ObservableObject {
    @Published private(set) var providers: [ProviderHealth] = []
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    private let discovery: any RoutingProviderDiscovering
    init(discovery: any RoutingProviderDiscovering = ProviderDiscovery()) { self.discovery = discovery }
    func refresh(claude: ClaudeCLIStatus) async {
        guard !checking else { return }
        if UISnapshotMode.enabled {
            providers = [.init(id: .claude, available: claude.loggedIn, status: claude.loggedIn ? "Connected" : "Not connected"),
                .init(id: .codex, available: false, status: "Not connected"),
                .init(id: .ollama, available: false, status: "Not connected")]
            return
        }
        checking = true
        providers = await discovery.discover(claude: claude)
        checking = false
    }
    /// Only a button action calls this; discovery never opens Terminal or a login flow.
    func connect(_ provider: ProviderHealth) {
        guard let command = provider.connectCommand else { return }
        var failure: NSDictionary?
        NSAppleScript(source: ClaudeConnection.terminalScript(command: command))?.executeAndReturnError(&failure)
        error = failure == nil ? nil : "Couldn’t open Terminal. Run the tool’s login there, or allow Terminal automation in System Settings."
    }
}

struct ProviderSettingsView: View {
    @ObservedObject var connection: ClaudeConnection = .shared
    @StateObject private var store = RoutingProviders()
    @ObservedObject private var watch = ModelWatchService.shared
    @AppStorage("routing.watchModels") private var watchModels = true
    @AppStorage("routing.trialGoodOutcomes") private var trialGoodOutcomes = 5
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Model routing").font(.headline)
            Toggle("Watch for new models", isOn: $watchModels)
            Text("Read-only model discovery weekly and at startup when overdue. Changes appear in Missions for review.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Stepper("Trial promotion: \(trialGoodOutcomes) verified good outcomes", value: $trialGoodOutcomes, in: 1...100)
            EventButton(id: "ProviderSettingsView.task", surface: "settings", watch.checking ? "Checking models…" : "Review models and outcomes") { Task { await watch.check(force: true) } }
                .disabled(watch.checking)
            if let error = watch.error { Text(UserFacingText.line(error)).font(.caption).foregroundStyle(DesignTokens.danger) }
            Text("Fit first. Usage only breaks equal-fit ties. Claude is the only required provider.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            ForEach(store.providers) { provider in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name(provider.id)).font(.subheadline)
                        Text(provider.status).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                        Text(provider.remaining.map { "\(Int($0 * 100))% usage left" } ?? "Usage left unavailable")
                            .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                        if provider.id == .claude { Text("Opus · Sonnet · Haiku · Fable (metered, explicit only)").font(.caption2) }
                    }
                    Spacer()
                    if provider.connectCommand != nil {
                        EventButton(id: "ProviderSettingsView.store_connect", surface: "settings", provider.id.isLocal ? "Connect local tool" : "Connect \(name(provider.id))") { store.connect(provider) }
                    } else if provider.id == .codex {
                        EventLink(id: "ProviderSettingsView.link1", surface: "ProviderSettingsView", "Install Codex", destination: URL(string: "https://developers.openai.com/codex/cli/")!)
                    }
                }
            }
            Text("API overflow uses each tool’s existing configuration. Pulsar never reads or stores credentials.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            if let error = store.error { Text(UserFacingText.line(error)).font(.caption) }
            EventButton(id: "ProviderSettingsView.press", surface: "settings", store.checking ? "Checking providers…" : "Check providers") {
                Task { await connection.check(); await store.refresh(claude: connection.status) }
            }.disabled(store.checking)
        }
        .padding(12)
        .task { await connection.check(); await store.refresh(claude: connection.status) }
    }
    private func name(_ id: ModelProvider) -> String {
        switch id {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .ollama: return "Ollama"
        case .lmstudio: return "LM Studio"
        case .codexOSS: return "Codex OSS"
        }
    }
}
