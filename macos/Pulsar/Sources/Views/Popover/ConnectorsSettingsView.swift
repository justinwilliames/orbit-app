import SwiftUI

/// Settings, Connectors. One row per connector declared in connectors.json, so a
/// new connector needs a data change only. Values go straight to the Keychain;
/// the view never shows or keeps a saved value, only whether one exists.
struct ConnectorsSettingsView: View {
    @StateObject private var state = ConnectorsState()

    var body: some View {
        Section {
            if state.rows.isEmpty {
                Text("No connectors in this build.").foregroundStyle(DesignTokens.textSecondary)
            }
            ForEach(state.rows) { row in
                ConnectorRowView(row: row, state: state)
            }
        } header: {
            Text("Connectors")
        } footer: {
            Text("Keys are stored only in your Mac's Keychain and handed to Orbit's local tools when they start. Nothing is sent anywhere except the service you connect.")
                .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
        }
        .onAppear { state.reload() }
    }
}

@MainActor
final class ConnectorsState: ObservableObject {
    @Published private(set) var rows: [ConnectorRow] = []
    @Published var notes: [String: String] = [:]
    @Published var busy: Set<String> = []

    private let catalog: ToolkitCatalog?
    private let store: ConnectorSecretStore

    init(catalog: ToolkitCatalog? = ToolkitCatalog.bundled(), store: ConnectorSecretStore = KeychainSecretStore()) {
        self.catalog = catalog
        self.store = store
    }

    private var model: ConnectorsModel? { catalog.map { ConnectorsModel(catalog: $0, store: store) } }

    func reload() { rows = model?.rows() ?? [] }

    func save(_ id: String, values: [String: String]) {
        do { try model?.save(id, values: values); notes[id] = "Saved to the Keychain." }
        catch { notes[id] = error.localizedDescription }
        reload()
    }

    func remove(_ id: String) {
        do { try model?.remove(id); notes[id] = "Removed." }
        catch { notes[id] = error.localizedDescription }
        reload()
    }

    func test(_ id: String) {
        guard let catalog, let connector = catalog.connectors.first(where: { $0.id == id }),
              let kit = catalog.toolkits.first(where: { $0.connectors.contains(id) }) else {
            notes[id] = "No toolkit uses this connector yet."
            return
        }
        guard let registrar = ToolkitRegistrar.live() else {
            notes[id] = "This build has no local tools engine."
            return
        }
        busy.insert(id)
        notes[id] = "Testing…"
        Task.detached(priority: .userInitiated) {
            let result = registrar.probe(connector, toolkit: kit)
            await MainActor.run {
                self.busy.remove(id)
                self.notes[id] = result.message
            }
        }
    }
}

private struct ConnectorRowView: View {
    let row: ConnectorRow
    @ObservedObject var state: ConnectorsState
    @State private var values: [String: String] = [:]
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(row.fields, id: \.key) { field in
                HStack {
                    Text(field.label).frame(width: 150, alignment: .leading)
                    let binding = Binding(get: { values[field.key, default: ""] }, set: { values[field.key] = $0 })
                    let prompt = field.isSaved ? "Saved. Type to replace" : (field.required ? "Required" : "Optional")
                    if field.secret {
                        SecureField(prompt, text: binding).textFieldStyle(.roundedBorder)
                    } else {
                        TextField(prompt, text: binding).textFieldStyle(.roundedBorder)
                    }
                }
            }
            HStack {
                EventButton(id: "Connectors.save.\(row.id)", surface: "settings", "Save") {
                    state.save(row.id, values: values)
                    values = [:]
                }.disabled(values.values.allSatisfy { $0.isEmpty })
                if row.testable {
                    EventButton(id: "Connectors.test.\(row.id)", surface: "settings", "Test") { state.test(row.id) }
                        .disabled(!row.hasAnySaved || state.busy.contains(row.id))
                }
                EventButton(id: "Connectors.remove.\(row.id)", surface: "settings", "Remove") { state.remove(row.id) }
                    .disabled(!row.hasAnySaved)
                Spacer()
                if let note = state.notes[row.id] {
                    Text(note).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                }
            }
        } label: {
            HStack {
                Text(row.name)
                Spacer()
                Text(row.connected ? "Connected" : "Not connected")
                    .font(.caption).foregroundStyle(row.connected ? DesignTokens.accentText : DesignTokens.textSecondary)
            }
        }
    }
}
