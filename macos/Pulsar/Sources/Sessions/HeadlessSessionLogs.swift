import SwiftUI
import AppKit

@MainActor
final class HeadlessSessionLogs: ObservableObject {
    static let shared = HeadlessSessionLogs()
    @Published var selected: LiveSession?
    @Published private(set) var text = ""
    @Published private(set) var error: String?
    private var task: Task<Void, Never>?
    func open(_ row: LiveSession) {
        selected = row
        task?.cancel()
        task = Task {
            await reload()
            for await _ in await LiveSessions.shared.updates() {
                guard !Task.isCancelled, selected != nil else { return }
                await reload()
            }
        }
    }
    func reload() async {
        guard let row = selected else { return }
        do { text = try await LiveSessions.shared.log(for: row.cliSessionId ?? row.id); error = nil }
        catch { self.error = "Session log unavailable. Retry when the CLI has written its transcript." }
    }
    func close() { task?.cancel(); task = nil; selected = nil }
}

struct HeadlessSessionLogPane: View {
    @ObservedObject var model: HeadlessSessionLogs
    let row: LiveSession
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(row.displayTitle).font(.headline)
                AccountNameTag(name: row.account)
                Spacer()
                if SessionLink.developerActions(), row.modelRoute?.provider == nil || row.modelRoute?.provider == .claude {
                EventButton(id: "HeadlessSessionLogs.copy_resume_command", surface: "HeadlessSessionLogs", "Copy resume command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("claude --resume \(row.cliSessionId ?? row.id)", forType: .string)
                }
                }
                EventButton(id: "HeadlessSessionLogs.close", surface: "HeadlessSessionLogs", "Close") { model.close() }
            }
            if let error = model.error {
                HStack { Label(error, systemImage: "exclamationmark.triangle"); EventButton(id: "HeadlessSessionLogs.retry", surface: "HeadlessSessionLogs", "Retry") { Task { await model.reload() } } }
            }
            ScrollView { Text(model.text.isEmpty ? "Waiting for transcript…" : model.text).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(20).frame(minWidth: 640, minHeight: 420)
    }
}
