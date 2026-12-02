import AppKit
import SwiftUI
import WebKit
import os.log

enum VoiceInputLog {
    static let log = OSLog(subsystem: "team.yourorbit.Pulsar", category: "voice")
    static func event(_ message: String) { os_log("%{public}@", log: log, type: .default, message) }
}

enum VoiceChatSettings {
    static let hotkeyEnabledKey = "voice.pushToTalkHotkeyEnabled"
    static func hotkeyEnabled(in defaults: UserDefaults = UISnapshotMode.defaults) -> Bool {
        defaults.bool(forKey: hotkeyEnabledKey)
    }
}

/// Ignore redirect decoration and compare the identity shared by /chat and /code links.
/// A bridge id and a chat id can differ; voice may still use the visible Claude composer.
enum VoiceConversation {
    static func normalized(_ url: URL?) -> String {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return "none" }
        parts.scheme = parts.scheme?.lowercased(); parts.host = parts.host?.lowercased()
        parts.query = nil; parts.fragment = nil
        if parts.port == 443 { parts.port = nil }
        parts.path = "/" + url.path.split(separator: "/").joined(separator: "/")
        return parts.string ?? "none"
    }
    static func id(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", url.host?.lowercased() == "claude.ai" else { return nil }
        let path = url.path.split(separator: "/").map(String.init)
        guard path.count == 2, ["chat", "code"].contains(path[0]) else { return nil }
        let value = path[1].hasPrefix("session_") ? String(path[1].dropFirst(8)) : path[1]
        return value.isEmpty ? nil : value
    }
    /// Freeze the visible destination across awaits while tolerating SPA URL decoration.
    static func samePage(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs else { return false }
        return same(lhs, rhs) || normalized(lhs) == normalized(rhs)
    }
    static func same(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let left = id(lhs), let right = id(rhs) else { return false }
        return left == right
    }
}

/// Page operations are injected so route tests use local HTML, never an account-backed URL.
@MainActor
struct VoiceComposerPage {
    let url: () -> URL?
    let isLoading: () -> Bool
    let generation: () -> Int
    let evaluate: (String) async throws -> Any?
    let focus: () -> Void

    init(webView: WKWebView, generation: @escaping () -> Int) {
        url = { [weak webView] in webView?.url }
        isLoading = { [weak webView] in webView?.isLoading ?? true }
        self.generation = generation
        evaluate = { [weak webView] script in
            guard let webView else { throw CancellationError() }
            return try await webView.evaluateJavaScript(script)
        }
        focus = { [weak webView] in
            guard let webView else { return }
            _ = webView.window?.makeFirstResponder(webView)
        }
    }
    init(url: @escaping () -> URL?, isLoading: @escaping () -> Bool, generation: @escaping () -> Int,
         evaluate: @escaping (String) async throws -> Any?, focus: @escaping () -> Void) {
        self.url = url; self.isLoading = isLoading; self.generation = generation
        self.evaluate = evaluate; self.focus = focus
    }
}

@MainActor
final class VoiceDraftRecovery: ObservableObject {
    static let shared = VoiceDraftRecovery()
    @Published var draft: String?
    var insert: () -> Void = {}
}

struct VoiceDraftToast: View {
    let draft: String
    let insert: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Voice draft retained").font(.headline)
            Text(draft).font(.caption).lineLimit(3).textSelection(.enabled)
            HStack {
                EventButton(id: "VoiceComposer.insert_voice_draft", surface: "chat", "Insert voice draft", action: insert)
                EventButton(id: "VoiceComposer.copy_voice_draft", surface: "chat", "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(draft, forType: .string)
                }
            }
        }.padding(10).background(DesignTokens.accentTint)
            .accessibilityIdentifier("voice-draft-retained")
    }
}
