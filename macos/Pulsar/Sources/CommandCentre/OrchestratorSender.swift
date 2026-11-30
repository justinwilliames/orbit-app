import AppKit
import CryptoKit
import Darwin
import SwiftUI
import WebKit

/// Shared page input path. Chat only inserts; Accept and Remove share the sole submission transaction.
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
            if (after === text) { window.__pulsarEditor = editor; window.__pulsarMessages = new Set(document.querySelectorAll('[data-testid="user-message"], [data-message-author-role="user"], [data-is-user-message="true"]')); }
            return after.includes(text) ? 'inserted' : after === before ? 'unchanged' : 'partial';
        })()
        """
    }

    static func confirmation(_ payload: String) -> String {
        """
        (() => [...document.querySelectorAll('[data-testid="user-message"], [data-message-author-role="user"], [data-is-user-message="true"]')]
            .some(e => !e.isContentEditable && !e.closest('[contenteditable="true"]')
                && !window.__pulsarMessages?.has(e)
                // Sites reflow whitespace when rendering a message, so match the per-send nonce
                // line and the via marker rather than the exact text.
                && \(encoded(payload)).split('\\n').filter(l => l.startsWith('[pulsar:') || l.startsWith('(via: one-click accept)') || l.startsWith('(via: one-click remove)'))
                    .every(l => (e.innerText || '').includes(l.trim()))))()
        """
    }
}

/// Frozen authorization: request identity and the instruction the person read.
struct AcceptedAction: Sendable {
    let requestID: String
    let context: SessionContext
    var hash: String { AcceptJournal.digest(requestID + "\n" + context.block() + "\n" + context.suggestedReply) }
}

struct AcceptJournal {
    enum Kind: String, Codable, CaseIterable { case accept, remove }
    enum State: String, Codable { case queued, dispatched, confirmed, unknown, cancelled }
    struct Entry: Codable, Equatable {
        let id: String
        let requestID: String
        let actionHash: String
        let nonce: String
        let destination: String
        let payloadDigest: String
        var title: String? = nil
        var state: State
        var kind: Kind = .accept
    }
    let url: URL
    static var application: Self {
        Self(url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulsar/accept-journal.jsonl"))
    }
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func read() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        // An interrupted append is an error, never permission to start an empty ledger.
        guard data.isEmpty || data.last == 10 else { throw CocoaError(.fileReadCorruptFile) }
        var latest: [String: Entry] = [:]
        for line in data.split(separator: 10) {
            let entry = try JSONDecoder().decode(Entry.self, from: Data(line))
            let hex = CharacterSet(charactersIn: "0123456789abcdef")
            guard !entry.id.isEmpty, !entry.requestID.isEmpty, UUID(uuidString: entry.nonce) != nil,
                  entry.actionHash.count == 64, entry.actionHash.unicodeScalars.allSatisfy(hex.contains),
                  entry.payloadDigest.count == 64, entry.payloadDigest.unicodeScalars.allSatisfy(hex.contains) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            latest[entry.id] = entry
        }
        return latest.values.sorted { $0.id < $1.id }
    }
    func append(_ entry: Entry) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        if entry.state == .queued || entry.state == .dispatched {
            // Re-read under the OS lock: a second app process must not authorize
            // an action from a stale in-memory snapshot of the journal.
            let saved = try read()
            let otherActive = saved.contains { $0.id != entry.id && ($0.requestID == entry.requestID || $0.actionHash == entry.actionHash) && $0.state != .cancelled }
            let previous = saved.first { $0.id == entry.id }
            guard !otherActive, entry.state != .dispatched || previous?.state == .queued,
                  entry.state != .queued || previous == nil else { throw CocoaError(.fileWriteFileExists) }
        }
        var data = try JSONEncoder().encode(entry); data.append(10)
        try file.write(contentsOf: data)
        try file.synchronize()
        guard fcntl(descriptor, F_FULLFSYNC) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let parent = Darwin.open(directory.path, O_RDONLY | O_CLOEXEC)
        guard parent >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(parent) }
        guard fsync(parent) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

// Missing kind means an Accept written by an earlier Pulsar version.
extension AcceptJournal.Entry {
    private enum CodingKeys: String, CodingKey {
        case id, requestID, actionHash, nonce, destination, payloadDigest, title, state, kind
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        requestID = try values.decode(String.self, forKey: .requestID)
        actionHash = try values.decode(String.self, forKey: .actionHash)
        nonce = try values.decode(String.self, forKey: .nonce)
        destination = try values.decode(String.self, forKey: .destination)
        payloadDigest = try values.decode(String.self, forKey: .payloadDigest)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        state = try values.decode(AcceptJournal.State.self, forKey: .state)
        kind = try values.decodeIfPresent(AcceptJournal.Kind.self, forKey: .kind) ?? .accept
    }
}

/// One native/page transaction shared by Chat, navigation, reload, Accept and Remove.
@MainActor
final class ComposerCoordinator {
    static let shared = ComposerCoordinator()
    private(set) var busy = false
    func acquire() async throws {
        while busy { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        busy = true
    }
    func release() { busy = false }
}

@MainActor
final class OrchestratorSender: ObservableObject {
    enum Phase: Equatable {
        case undoable, sending, sent, unconfirmed, persistenceFailed, notAttempted
        var notice: String {
            switch self {
            case .undoable: return "Queued for Orchestrator — Undo available"
            case .sending: return "Sending to Orchestrator…"
            case .sent: return "Shown in Orchestrator conversation"
            case .unconfirmed: return "Couldn't confirm — check the Orchestrator"
            case .persistenceFailed: return "Orchestrator journal unavailable — sending locked"
            case .notAttempted: return "Not sent — check the Orchestrator composer, then retry"
            }
        }
    }
    enum Delivery { case notAttempted, unknown, confirmed }
    static let shared = OrchestratorSender()
    @Published private(set) var phases: [String: Phase] = [:]
    @Published private(set) var accepted = Set<String>()
    @Published private(set) var journalError: String?
    @Published private(set) var entries: [String: AcceptJournal.Entry] = [:]
    private var pending: [String: Task<Void, Never>] = [:]
    private var taskNonces: [String: String] = [:]
    private let journal: AcceptJournal
    private let delay: (Duration) async throws -> Void
    private let deliver: ((SessionContext, String) async -> Bool)?

    init(journal: AcceptJournal = .application,
         delay: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         deliver: ((SessionContext, String) async -> Bool)? = nil) {
        self.journal = journal; self.delay = delay; self.deliver = deliver
        restore()
    }
    func restore() {
        guard pending.isEmpty else { return }
        do {
            var restored = try journal.read()
            for index in restored.indices {
                if restored[index].state == .dispatched || restored[index].state == .queued {
                    restored[index].state = restored[index].state == .dispatched ? .unknown : .cancelled
                    try journal.append(restored[index])
                }
            }
            entries = Dictionary(uniqueKeysWithValues: restored.map { ($0.id, $0) })
            phases = [:]; accepted = []
            for entry in restored {
                switch entry.state {
                case .confirmed: accepted.insert(entry.requestID); phases[entry.requestID] = .sent
                case .unknown, .dispatched: phases[entry.requestID] = .unconfirmed
                case .queued, .cancelled: break
                }
            }
            // Earlier versions persisted only confirmed IDs. Keep those guards on upgrade.
            let legacy = journal.url.deletingLastPathComponent().appendingPathComponent("accepted.json")
            if legacy != journal.url, FileManager.default.fileExists(atPath: legacy.path) {
                accepted.formUnion(try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: legacy)))
            }
            journalError = nil
        } catch { journalError = "Couldn't read or save the Orchestrator journal. Repair the journal and choose Retry journal; uncertain sends remain locked." }
    }
    func canAccept(_ id: String) -> Bool {
        journalError == nil && !accepted.contains(id) && (phases[id] == nil || phases[id] == .notAttempted)
    }
    private func persist(_ entry: AcceptJournal.Entry) throws {
        do { try journal.append(entry); entries[entry.id] = entry }
        catch { journalError = "Couldn't save Orchestrator journal. No further sends are allowed until it is repaired."; throw error }
    }

    /// Only explicit Accept and Remove activations can queue a submission.
    func accept(_ action: AcceptedAction) {
        guard !action.context.suggestedReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        enqueue(action.context, itemID: action.requestID, hash: action.hash, kind: .accept)
    }

    @discardableResult
    func remove(_ context: SessionContext, requestID: String) -> Bool {
        guard context.id.hasPrefix("local_"), SessionLink.canOpen(context.id) else { return false }
        // Each deliberate click has its own identity: a session can be removed again after new activity.
        return enqueue(context, itemID: requestID,
                       hash: AcceptJournal.digest("remove\n" + requestID + "\n" + context.id), kind: .remove)
    }

    @discardableResult
    private func enqueue(_ context: SessionContext, itemID: String, hash: String, kind: AcceptJournal.Kind) -> Bool {
        guard canAccept(itemID),
              !entries.values.contains(where: { $0.actionHash == hash && $0.state != .cancelled }) else { return false }
        let destination = deliver == nil ? ChiefOfStaffWebModel.shared.sessionURL : URL(string: "https://claude.ai/code/session_fixture")!
        guard ChiefOfStaffWebModel.isClaude(destination), destination.path.hasPrefix("/code/") else {
            phases[itemID] = .notAttempted
            return false
        }
        let nonce = UUID().uuidString.lowercased()
        var entry = AcceptJournal.Entry(id: UUID().uuidString, requestID: itemID, actionHash: hash,
            nonce: nonce, destination: destination.absoluteString, payloadDigest: AcceptJournal.digest(Self.messageText(context, nonce: nonce, kind: kind)), title: context.title, state: .queued, kind: kind)
        do { try persist(entry) } catch { phases[itemID] = .persistenceFailed; return false }
        phases[itemID] = .undoable
        taskNonces[itemID] = nonce
        pending[itemID] = Task { [weak self] in
            guard let self else { return }
            defer { if self.taskNonces[itemID] == nonce { self.pending[itemID] = nil; self.taskNonces[itemID] = nil } }
            do {
                try await self.delay(.seconds(5))
                guard !Task.isCancelled, self.taskNonces[itemID] == nonce else { return }
                // Remove's global Undo window ends at five seconds, even if the composer is busy.
                if kind == .remove { self.phases[itemID] = .sending }
                try await ComposerCoordinator.shared.acquire()
            } catch { return }
            defer { ComposerCoordinator.shared.release() }
            guard !Task.isCancelled, self.phases[itemID] == (kind == .remove ? .sending : .undoable), self.taskNonces[itemID] == nonce, self.journalError == nil else { return }
            let boundary: (String) throws -> Void = { destination in
                guard !Task.isCancelled, self.phases[itemID] == (kind == .remove ? .sending : .undoable), destination == entry.destination else { throw CancellationError() }
                entry.state = .dispatched
                try self.persist(entry) // durable intent BEFORE the only Enter dispatch
                self.phases[itemID] = .sending
            }
            let outcome: Delivery
            if let deliver = self.deliver {
                do { try boundary(destination.absoluteString); outcome = await deliver(context, nonce) ? .confirmed : .unknown }
                catch { outcome = .notAttempted }
            } else {
                outcome = await Self.sendAccepted(context, nonce: nonce, destination: destination, kind: kind, beforeDispatch: boundary)
            }
            entry.state = outcome == .confirmed ? .confirmed : outcome == .unknown ? .unknown : .cancelled
            do { try self.persist(entry) } catch {
                self.phases[itemID] = entry.state == .cancelled ? .persistenceFailed : .unconfirmed
                return
            }
            switch outcome {
            case .confirmed: self.accepted.insert(itemID); self.phases[itemID] = .sent
            case .unknown: self.phases[itemID] = .unconfirmed
            case .notAttempted: self.phases[itemID] = .notAttempted
            }
        }
        return true
    }
    func undo(_ id: String) {
        guard phases[id] == .undoable else { return }
        pending.removeValue(forKey: id)?.cancel()
        taskNonces[id] = nil
        guard var entry = entries.values.first(where: { $0.requestID == id && $0.state == .queued }) else { return }
        entry.state = .cancelled
        do { try persist(entry); phases[id] = nil } catch { phases[id] = .persistenceFailed }
    }
    func label(for id: String) -> String { entries.values.first { $0.requestID == id }?.title ?? "Proposal" }
    func checkConversation(_ id: String) {
        guard let entry = entries.values.first(where: { $0.requestID == id && $0.state == .unknown }),
              let url = URL(string: entry.destination), ChiefOfStaffWebModel.isClaude(url), url.path.hasPrefix("/code/") else { return }
        Task {
            do { try await ComposerCoordinator.shared.acquire() } catch { return }
            defer { ComposerCoordinator.shared.release() }
            guard let webView = await ChiefOfStaffWebModel.shared.conversationWebView(at: url) else { return }
            let generation = ChiefOfStaffWebModel.shared.documentGeneration
            let values = try? await webView.evaluateJavaScript("""
                (() => [...document.querySelectorAll('[data-testid="user-message"], [data-message-author-role="user"], [data-is-user-message="true"]')]
                    .filter(e => !e.isContentEditable && !e.closest('[contenteditable="true"]'))
                    .map(e => (e.innerText || '').replace(/\\r\\n/g, '\\n')))()
                """) as? [String]
            guard webView.url == url, ChiefOfStaffWebModel.shared.documentGeneration == generation,
                  values?.contains(where: { AcceptJournal.digest($0) == entry.payloadDigest }) == true else { return }
            var confirmed = entry; confirmed.state = .confirmed
            do { try self.persist(confirmed); self.accepted.insert(id); self.phases[id] = .sent } catch { self.phases[id] = .unconfirmed }
        }
    }
    func cancelQueued() { for id in Array(phases.keys) where phases[id] == .undoable { undo(id) } }

    static func acceptedText(_ context: SessionContext, nonce: String) -> String {
        context.block() + "\n\nAccepted: " + context.suggestedReply + "\n(via: one-click accept) [pulsar:\(nonce)]"
    }
    static func removedText(_ context: SessionContext, nonce: String) -> String {
        """
        [Pulsar session]
        Local id: \(context.id)
        Title: \(context.title)
        [/Pulsar session]

        Please mark this session as done in the sidebar (mark_completed on \(context.id)). Don't archive or delete it.
        (via: one-click remove) [pulsar:\(nonce)]
        """
    }
    static func messageText(_ context: SessionContext, nonce: String, kind: AcceptJournal.Kind) -> String {
        switch kind {
        case .accept: return acceptedText(context, nonce: nonce)
        case .remove: return removedText(context, nonce: nonce)
        }
    }
    static func sendAccepted(_ context: SessionContext, nonce: String, destination expectedDestination: URL,
                             kind: AcceptJournal.Kind = .accept, beforeDispatch: (String) throws -> Void) async -> Delivery {
        guard let webView = await ChiefOfStaffWebModel.shared.acceptedWebView(expectedURL: expectedDestination) else { return .notAttempted }
        let destination = webView.url
        let generation = ChiefOfStaffWebModel.shared.documentGeneration
        return await performSubmission(context, nonce: nonce, kind: kind, evaluate: { script in
            guard webView.url == destination, !webView.isLoading,
                  ChiefOfStaffWebModel.shared.documentGeneration == generation else { throw PageChanged.destination }
            return try await webView.evaluateJavaScript(script) ?? NSNull()
        }, beforeDispatch: { try beforeDispatch(destination?.absoluteString ?? "") })
    }
    private enum PageChanged: Error { case destination }

    static func submitOnce(_ context: SessionContext, nonce: String,
                           evaluate: (String) async throws -> Any,
                           pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
                           now: () -> Date = Date.init) async -> Bool {
        await performSubmission(context, nonce: nonce, evaluate: evaluate, beforeDispatch: {}, pause: pause, now: now) == .confirmed
    }
    static func performSubmission(_ context: SessionContext, nonce: String, kind: AcceptJournal.Kind = .accept,
                           evaluate: (String) async throws -> Any,
                           beforeDispatch: () throws -> Void,
                           pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
                           now: () -> Date = Date.init) async -> Delivery {
        let text = messageText(context, nonce: nonce, kind: kind)
        var possibleDispatch = false
        do {
            let inserted = try await evaluate(OrchestratorComposer.insertion(text, requiresEmpty: true)) as? String
            guard inserted == "inserted" else { return .notAttempted }
            try beforeDispatch()
            possibleDispatch = true
            let dispatched = try await evaluate("""
                (() => {
                    \(OrchestratorComposer.findEditor)
                    const normalize = s => s.replace(/\\r\\n/g, '\\n');
                    if (!editor || editor !== window.__pulsarEditor || normalize(editor.value ?? editor.innerText ?? '') !== normalize(\(OrchestratorComposer.encoded(text)))) return false;
                    editor.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', shiftKey: false, bubbles: true, cancelable: true }));
                    return true;
                })()
                """) as? Bool
            guard dispatched == true else { return .notAttempted }
            let deadline = now().addingTimeInterval(10)
            while now() < deadline {
                if try await evaluate(OrchestratorComposer.confirmation(text)) as? Bool == true { return .confirmed }
                try await pause()
            }
        } catch { return error is PageChanged ? .notAttempted : possibleDispatch ? .unknown : .notAttempted }
        return .unknown
    }
}

/// Root-level lifetime: scrolling, switching areas and card removal cannot hide Undo.
struct AcceptStatusBanner: View {
    @ObservedObject var store: AgentMapStore
    @ObservedObject private var sender = OrchestratorSender.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = sender.journalError {
                HStack { Text(error); Button("Retry journal") { sender.restore() } }
            }
            if let error = store.removalError {
                HStack { Text(error); Button("Retry removals") { store.loadRemoved() } }
            }
            // Only the newest action that can still be undone; outcomes and old failures stay in
            // the journal, never stacked in the window.
            ForEach(sender.phases.filter { $0.value == .undoable }.keys.sorted().suffix(1), id: \.self) { id in
                if let phase = sender.phases[id], phase != .sent {
                    HStack {
                        let isRemove = sender.entries.values.contains { $0.requestID == id && $0.kind == .remove }
                        Text(isRemove && phase == .undoable ? "Removed " + sender.label(for: id) + "." : sender.label(for: id) + " · " + phase.notice).lineLimit(2)
                        Spacer()
                        if phase == .undoable {
                            Button("Undo") {
                                if isRemove { store.undoRemove(id) } else { sender.undo(id) }
                            }.accessibilityLabel("Undo queued \(isRemove ? "Remove" : "Accept") for \(id)")
                        } else {
                            Button("Open Orchestrator") {
                                NotificationCenter.default.post(name: SessionLink.showOrchestrator, object: nil)
                                if let entry = sender.entries.values.first(where: { $0.requestID == id }),
                                   let url = URL(string: entry.destination), ChiefOfStaffWebModel.isClaude(url) { ChiefOfStaffWebModel.shared.openSession(url) }
                            }
                            if phase == .unconfirmed { Button("Check conversation") { sender.checkConversation(id) } }
                        }
                    }
                }
            }
        }
        .pulsarText(.label).padding(.horizontal, 16)
        .padding(.vertical, sender.phases.values.contains(.undoable) || sender.journalError != nil || store.removalError != nil ? 10 : 0)
        .background(sender.phases.values.contains(.undoable) || sender.journalError != nil || store.removalError != nil ? DesignTokens.raised : .clear, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium))
        .frame(maxWidth: 420, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .background {
            Button("Undo queued actions") {
                store.undoQueuedActions()
            }.keyboardShortcut("z", modifiers: [.command, .shift]).hidden()
        }
    }
}
