import AppKit
import SwiftUI
import WebKit

/// Shared page input path. Chat only inserts; the sole submission is in sendAccepted.
enum OrchestratorComposer {
    static let findEditor = """
        const editors = [...document.querySelectorAll('[contenteditable="true"], textarea')]
            .filter(e => e.getClientRects().length && !e.disabled && !e.readOnly
                && !e.closest('[aria-hidden="true"]'));
        const editor = editors.length === 1 ? editors[0] : null;
        """

    static func encoded(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [text])
        return String(decoding: data, as: UTF8.self) + "[0]"
    }

    static func insertion(_ text: String, requiresEmpty: Bool = false) -> String {
        """
        (() => {
            \(findEditor)
            if (!editor) return 'missing';
            const before = editor.value ?? editor.innerText ?? '';
            if (\(requiresEmpty ? "true" : "false") && before.trim()) return 'occupied';
            const text = \(encoded(text));
            editor.focus();
            const end = () => {
                if (editor.tagName === 'TEXTAREA') {
                    editor.setSelectionRange(editor.value.length, editor.value.length);
                } else {
                    const range = document.createRange(); range.selectNodeContents(editor); range.collapse(false);
                    const selection = window.getSelection(); selection.removeAllRanges(); selection.addRange(range);
                }
            };
            end();
            document.execCommand('insertText', false, text);
            const after = editor.value ?? editor.innerText ?? '';
            end();
            return after.includes(text) ? 'inserted' : after === before ? 'unchanged' : 'partial';
        })()
        """
    }

    static func confirmation(_ marker: String) -> String {
        // Never match the composer, a preview, or an assistant's quotation.
        """
        (() => [...document.querySelectorAll('[data-testid="user-message"], [data-message-author-role="user"], [data-is-user-message="true"]')]
            .some(e => !e.isContentEditable && !e.closest('[contenteditable="true"]')
                && (e.innerText || '').includes(\(encoded(marker)))))()
        """
    }
}

struct AcceptedIDsStore {
    var url: URL
    static var application: Self {
        Self(url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pulsar/accepted.json"))
    }
    func read() -> Set<String> {
        guard let data = try? Data(contentsOf: url), let ids = try? JSONDecoder().decode(Set<String>.self, from: data) else { return [] }
        return ids
    }
    func write(_ ids: Set<String>) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ids).write(to: url, options: .atomic)
    }
}

@MainActor
final class OrchestratorSender: ObservableObject {
    enum Phase: Equatable {
        case undoable, sending, sent, unconfirmed, persistenceFailed
        var notice: String {
            switch self {
            case .undoable, .sending: return "Sending to Orchestrator…"
            case .sent: return "Sent to Orchestrator"
            case .unconfirmed: return "Couldn't confirm — open the Orchestrator"
            case .persistenceFailed: return "Sent — couldn't save acceptance"
            }
        }
    }
    static let shared = OrchestratorSender()
    @Published private(set) var phases: [String: Phase] = [:]
    @Published private(set) var accepted: Set<String>
    private var pending: [String: Task<Void, Never>] = [:]
    private var nonces: [String: String] = [:]
    private var attempted = Set<String>()
    private var transportBusy = false
    private var transportWaiters: [CheckedContinuation<Void, Never>] = []
    private let persistence: AcceptedIDsStore
    private let delay: (Duration) async throws -> Void
    private let deliver: (SessionContext, String) async -> Bool

    init(persistence: AcceptedIDsStore = .application,
         delay: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         deliver: ((SessionContext, String) async -> Bool)? = nil) {
        self.persistence = persistence
        self.delay = delay
        self.deliver = deliver ?? { context, nonce in await Self.sendAccepted(context, nonce: nonce) }
        accepted = persistence.read()
    }

    func canAccept(_ id: String) -> Bool { !accepted.contains(id) && phases[id] == nil }

    /// Called only by an explicit Accept button. No task observes sessions to start sends.
    func accept(itemID: String, context: SessionContext) {
        guard canAccept(itemID), !context.suggestedReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let nonce = String(UUID().uuidString.prefix(8)).lowercased()
        nonces[itemID] = nonce
        phases[itemID] = .undoable
        pending[itemID] = Task { [weak self] in
            guard let self else { return }
            do { try await self.delay(.seconds(5)) } catch { return }
            guard !Task.isCancelled, self.nonces[itemID] == nonce, self.phases[itemID] == .undoable,
                  self.attempted.insert(itemID + ":" + nonce).inserted else { return }
            self.phases[itemID] = .sending
            await self.acquireTransport()
            let confirmed = await self.deliver(context, nonce)
            self.releaseTransport()
            if confirmed {
                self.accepted.insert(itemID)
                do {
                    try self.persistence.write(self.accepted)
                    self.phases[itemID] = .sent
                } catch {
                    self.phases[itemID] = .persistenceFailed
                    NSLog("Pulsar Accept item=%@ nonce=%@ persistence failed: %@", itemID, nonce, error.localizedDescription)
                }
            } else { self.phases[itemID] = .unconfirmed }
            self.pending[itemID] = nil
            NSLog("Pulsar Accept item=%@ nonce=%@ outcome=%@", itemID, nonce, self.phases[itemID]!.notice)
        }
    }

    func undo(_ id: String) {
        guard phases[id] == .undoable else { return }
        pending.removeValue(forKey: id)?.cancel()
        nonces[id] = nil
        phases[id] = nil
        NSLog("Pulsar Accept item=%@ outcome=undone", id)
    }

    // A persistent page has one composer: serialize distinct explicit accepts too.
    private func acquireTransport() async {
        if transportBusy { await withCheckedContinuation { transportWaiters.append($0) } }
        else { transportBusy = true }
    }

    private func releaseTransport() {
        if transportWaiters.isEmpty { transportBusy = false }
        else { transportWaiters.removeFirst().resume() }
    }

    static func acceptedText(_ context: SessionContext, nonce: String) -> String {
        context.block() + "\n\nAccepted: " + context.suggestedReply + "\n(via: one-click accept) [pulsar:\(nonce)]"
    }

    /// The only submission path. It targets the persistent Orchestrator without changing tabs.
    static func sendAccepted(_ context: SessionContext, nonce: String) async -> Bool {
        guard let webView = await ChiefOfStaffWebModel.shared.acceptedWebView() else { return false }
        let destination = webView.url
        return await submitOnce(context, nonce: nonce, evaluate: { script in
            guard webView.url == destination, !webView.isLoading else { throw PageChanged.destination }
            return try await webView.evaluateJavaScript(script) ?? NSNull()
        })
    }

    private enum PageChanged: Error { case destination }

    // Injectable page boundary: tests exercise the real insert/dispatch/confirmation sequence.
    static func submitOnce(_ context: SessionContext, nonce: String,
                           evaluate: (String) async throws -> Any,
                           pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
                           now: () -> Date = Date.init) async -> Bool {
        let text = acceptedText(context, nonce: nonce)
        let marker = "(via: one-click accept) [pulsar:\(nonce)]"
        do {
            let inserted = try await evaluate(OrchestratorComposer.insertion(text, requiresEmpty: true)) as? String
            guard inserted == "inserted" else { return false }
            // Exactly one dispatch, even if WebKit fails after handing it to the page.
            let dispatched = try await evaluate("""
                (() => {
                    \(OrchestratorComposer.findEditor)
                    if (!editor || !(editor.value ?? editor.innerText ?? '').includes(\(OrchestratorComposer.encoded(text)))) return false;
                    editor.focus();
                    editor.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', shiftKey: false, bubbles: true, cancelable: true }));
                    return true;
                })()
                """) as? Bool
            guard dispatched == true else { return false }
            let deadline = now().addingTimeInterval(10)
            while now() < deadline {
                if try await evaluate(OrchestratorComposer.confirmation(marker)) as? Bool == true { return true }
                try await pause()
            }
        } catch { NSLog("Pulsar Accept nonce=%@ page error: %@", nonce, error.localizedDescription) }
        return false
    }
}
