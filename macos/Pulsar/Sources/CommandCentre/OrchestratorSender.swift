import AppKit
import CryptoKit
import Darwin
import SwiftUI
import WebKit

/// Page-only input: works in the persistent off-screen web view without a key window.
/// Chat inserts; only explicit Accept and committed Remove actions submit.
enum OrchestratorComposer {
    static let findEditor = """
        const content = e => (e.value ?? e.innerText ?? '').replace(/\\r\\n/g, '\\n').trimEnd();
        const usable = e => !e.disabled && !e.readOnly && !e.hidden && !e.closest('[aria-hidden="true"], [hidden], [inert]')
            && (!e.getClientRects || (e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden'));
        const candidates = root => [...root.querySelectorAll('.ProseMirror[contenteditable="true"], [contenteditable="true"][role="textbox"], textarea')].filter(usable);
        const main = document.querySelector('main') || document;
        const forms = [...main.querySelectorAll('form')].filter(f => candidates(f).length);
        const form = forms.length === 1 ? forms[0] : null;
        const editors = candidates(form || main);
        const rich = editors.filter(e => e.matches('.ProseMirror[contenteditable="true"]'));
        const textboxes = editors.filter(e => e.matches('[contenteditable="true"][role="textbox"]'));
        const editor = forms.length > 1 ? null : rich.length === 1 ? rich[0]
            : textboxes.length === 1 ? textboxes[0] : editors.length === 1 ? editors[0] : null;
        """

    static func encoded(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [text])
        return String(decoding: data, as: UTF8.self) + "[0]"
    }

    static let selectAll = """
        editor.focus();
        if (editor.tagName === 'TEXTAREA') editor.setSelectionRange(0, editor.value.length);
        else {
            const range = document.createRange(); range.selectNodeContents(editor);
            const selection = window.getSelection(); selection.removeAllRanges(); selection.addRange(range);
        }
        """

    static let messages = "document.querySelectorAll('[data-testid=\"user-message\"], [data-message-author-role=\"user\"], [data-is-user-message=\"true\"]')"

    static func insertion(_ text: String, requiresEmpty: Bool = false, retry: Bool = false, separateDraft: Bool = false, preserveLineBreaks: Bool = false) -> String {
        """
        (() => {
            \(findEditor)
            if (!editor) return 'missing';
            const before = content(editor);
            const existing = before.trim() ? (editor.value ?? editor.innerText ?? '').replace(/\\r\\n/g, '\\n') : '';
            const text = (\(separateDraft ? "true" : "false") && before.trim() ? '\\n\\n' : '') + \(encoded(text));
            if (\(requiresEmpty ? "true" : "false") && before.trim() && before !== text) return 'occupied';
            if (!\(retry ? "true" : "false")) window.__pulsarMessages = new Set(\(messages));
            window.__pulsarEditor = editor;
            window.__pulsarPayload = text;
            \(selectAll)
            if (!\(requiresEmpty ? "true" : "false")) {
                if (editor.tagName === 'TEXTAREA') editor.setSelectionRange(editor.value.length, editor.value.length);
                else window.getSelection().collapseToEnd();
            }
            const expected = (\(requiresEmpty ? "true" : "false") ? text : existing + text).trimEnd();
            if (\(preserveLineBreaks ? "true" : "false") && editor.tagName !== 'TEXTAREA') {
                // ProseMirror paragraphs can turn one newline into two in innerText.
                // Insert soft breaks without dispatching an Enter key or submitting.
                text.split('\\n').forEach((line, index) => {
                    if (index) document.execCommand('insertLineBreak', false, null);
                    if (line) document.execCommand('insertText', false, line);
                });
            } else document.execCommand('insertText', false, text);
            if (content(editor) === before && editor.tagName === 'TEXTAREA' && expected !== before) {
                const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
                setter.call(editor, \(requiresEmpty ? "true" : "false") ? text : existing + text);
            }
            editor.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: text}));
            const after = content(editor);
            return after === expected ? 'inserted' : after === before ? 'unchanged' : 'partial';
        })()
        """
    }

    // This adapter version identifies a known composer shape. An unfamiliar page
    // receives no input; the caller retains the line on the clipboard instead.
    static let draftAdapterVersion = 1
    static func draftInsertion(_ text: String) -> String {
        """
        (() => {
            \(findEditor)
            const declared = document.querySelector('meta[name="pulsar-composer-version"]')?.content;
            if (declared && declared !== '\(draftAdapterVersion)') return 'unsupported-version';
            if (!editor) return 'missing';
            const richV1 = editor.matches('.ProseMirror[contenteditable="true"]');
            const textareaV1 = editor.tagName === 'TEXTAREA' && (
                /message|reply|ask|prompt/i.test(editor.getAttribute('placeholder') || editor.getAttribute('aria-label') || '')
                || editor.getAttribute('data-testid') === 'chat-input');
            if (!richV1 && !textareaV1) return 'unsupported-version';
            window.__pulsarDraftAdapterVersion = \(draftAdapterVersion);
            return \(insertion(text, separateDraft: true));
        })()
        """
    }

    static let voiceAdapterVersion = 2
    static func voiceInsertion(_ text: String) -> String {
        """
        (() => {
            \(findEditor)
            const declared = document.querySelector('meta[name="pulsar-composer-version"]')?.content;
            if (declared && !['1', '\(voiceAdapterVersion)'].includes(declared)) return 'unsupported-version';
            if (!editor) return 'missing';
            const supportedRich = editor.matches('.ProseMirror[contenteditable="true"]');
            const textarea = editor.tagName === 'TEXTAREA' && (
                /message|reply|ask|prompt/i.test((editor.getAttribute('placeholder') || '') + ' ' + (editor.getAttribute('aria-label') || ''))
                || ['chat-input', 'prompt-textarea'].includes(editor.getAttribute('data-testid'))
                || editor.id === 'prompt-textarea');
            if (!supportedRich && !textarea) return 'unsupported-version';
            window.__pulsarVoiceAdapterVersion = \(voiceAdapterVersion);
            window.__pulsarVoiceCanSubmit = !content(editor).trim();
            const result = \(insertion(text, separateDraft: true, preserveLineBreaks: true));
            if (result === 'inserted') window.__pulsarVoiceDraft = content(editor);
            return result;
        })()
        """
    }

    /// The complete resulting draft is frozen at insertion, so opting in can never send edits made later.
    static var dispatchCurrentVoiceDraft: String {
        """
        (() => {
            if (window.__pulsarVoiceAdapterVersion !== \(voiceAdapterVersion) || !window.__pulsarVoiceDraft) return 'changed';
            if (!window.__pulsarVoiceCanSubmit) return 'occupied';
            return \(dispatchJavaScript("window.__pulsarVoiceDraft"));
        })()
        """
    }

    static func confirmation(_ payload: String) -> String {
        """
        (() => {
            \(findEditor)
            if (!editor || (content(editor)).trim()) return false;
            const payload = \(encoded(payload));
            const nonce = payload.match(/\\[pulsar:[^\\]]+\\]/)?.[0];
            const via = payload.includes('one-click remove') ? '(via: one-click remove)' : '(via: one-click accept)';
            return !!nonce && [...\(messages)].some(e => !e.isContentEditable && !e.closest('[contenteditable="true"]')
                && !window.__pulsarMessages?.has(e) && (e.innerText || '').includes(nonce) && (e.innerText || '').includes(via));
        })()
        """
    }

    static func holds(_ text: String) -> String {
        "(() => { \(findEditor) return !!editor && (content(editor)) === \(encoded(text)); })()"
    }

    static func clear(_ text: String) -> String {
        """
        (() => {
            \(findEditor)
            if (!editor) return false;
            // Leave a pre-existing private draft alone; remove any text from our transaction.
            const value = content(editor);
            if (!value.trim()) return true;
            if (!(window.__pulsarPayload === \(encoded(text)) && editor === window.__pulsarEditor) && !value.includes(\(encoded(text)))) return false;
            \(selectAll)
            document.execCommand('delete', false, null);
            if ((content(editor)).trim()) {
                if (editor.tagName === 'TEXTAREA') {
                    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(editor, '');
                } else window.getSelection().deleteFromDocument();
            }
            editor.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'deleteContentBackward', data: null}));
            return !(content(editor)).trim();
        })()
        """
    }

    static func dispatch(_ text: String) -> String { dispatchJavaScript(encoded(text)) }

    private static func dispatchJavaScript(_ payload: String) -> String {
        """
        (() => {
            \(findEditor)
            if (!editor || editor !== window.__pulsarEditor || (content(editor)) !== \(payload)) return 'changed';
            const composerForm = editor.closest('form');
            const scope = composerForm || main;
            const button = composerForm?.querySelector('button[type="submit"]')
                || [...scope.querySelectorAll('button[aria-label]')].find(b => /send/i.test(b.getAttribute('aria-label') || ''));
            if (button) {
                if (button.disabled || button.getAttribute('aria-disabled') === 'true') return 'disabled';
                button.click();
            } else {
                for (const type of ['keydown', 'keypress', 'keyup'])
                    editor.dispatchEvent(new KeyboardEvent(type, { key: 'Enter', code: 'Enter', shiftKey: false, bubbles: true, cancelable: true }));
            }
            return 'dispatched';
        })()
        """
    }
}

/// Frozen authorization: request identity and the instruction the person read.
struct AcceptedAction: Equatable, Sendable {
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
        var transportVersion: Int = 2
        var dismissed: Bool = false
        var createdAt: Date = Date()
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
        case id, requestID, actionHash, nonce, destination, payloadDigest, title, state, kind, transportVersion, dismissed, createdAt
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
        let rawState = try values.decode(String.self, forKey: .state)
        guard let decodedState = rawState == "notSent" ? .cancelled : AcceptJournal.State(rawValue: rawState) else {
            throw DecodingError.dataCorruptedError(forKey: .state, in: values, debugDescription: "Unknown send state")
        }
        state = decodedState
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        transportVersion = try values.decodeIfPresent(Int.self, forKey: .transportVersion) ?? 1
        dismissed = try values.decodeIfPresent(Bool.self, forKey: .dismissed) ?? false
        kind = try values.decodeIfPresent(AcceptJournal.Kind.self, forKey: .kind) ?? .accept
    }
}

/// One native/page transaction shared by Chat, navigation, reload, Accept and Remove.
@MainActor
final class ComposerCoordinator {
    static let shared = ComposerCoordinator()
    private(set) var busy = false
    func acquire() async throws {
        while busy { try await SafeSleep.sleep(.milliseconds(50)) }
        try Task.checkCancellation()
        busy = true
    }
    /// Voice never waits indefinitely behind a delivery or navigation transaction.
    func tryAcquire() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }
    func release() { busy = false }
}

@MainActor
final class OrchestratorSender: ObservableObject {
    enum Phase: Equatable {
        case sending, sent, unconfirmed, persistenceFailed, notAttempted
        var notice: String {
            switch self {
            case .sending: return "Sending to Pulsar…"
            case .sent: return "Shown in Pulsar conversation"
            case .unconfirmed: return "Couldn't confirm — check Pulsar"
            case .persistenceFailed: return "Pulsar journal unavailable — sending locked"
            case .notAttempted: return "Couldn't confirm — retry available"
            }
        }
    }
    enum Delivery { case notAttempted, unknown, confirmed }
    static let shared = OrchestratorSender()
    @Published private(set) var phases: [String: Phase] = [:]
    @Published private(set) var accepted = Set<String>()
    @Published private(set) var dismissedRequests = Set<String>()
    @Published private(set) var journalError: String?
    @Published private(set) var entries: [String: AcceptJournal.Entry] = [:]
    private var pending: [String: Task<Void, Never>] = [:]
    private var taskNonces: [String: String] = [:]
    private let journal: AcceptJournal
    let activity: ActionActivity
    private let delay: (Duration) async throws -> Void
    private let deliver: ((SessionContext, String) async -> Bool)?

    init(journal: AcceptJournal = .application,
         delay: @escaping (Duration) async throws -> Void = { try await SafeSleep.sleep($0) },
         deliver: ((SessionContext, String) async -> Bool)? = nil, activity: ActionActivity? = nil) {
        self.journal = journal; self.delay = delay; self.deliver = deliver
        self.activity = activity ?? (journal.url == AcceptJournal.application.url ? .shared : ActionActivity(url: journal.url.appendingPathExtension("activity.json")))
        restore()
    }
    func restore() {
        guard !UISnapshotMode.enabled, pending.isEmpty else { return }
        do {
            var restored = try journal.read()
            for index in restored.indices {
                let previous = restored[index]
                if restored[index].transportVersion < 2 && [.unknown, .dispatched, .cancelled].contains(restored[index].state) {
                    restored[index].dismissed = true
                }
                if restored[index].state == .dispatched || restored[index].state == .queued {
                    restored[index].state = restored[index].state == .dispatched ? .unknown : .cancelled
                }
                if restored[index] != previous { try journal.append(restored[index]) }
            }
            entries = Dictionary(uniqueKeysWithValues: restored.map { ($0.id, $0) })
            phases = [:]; accepted = []
            for entry in restored {
                activity.restore(id: entry.id, kind: entry.kind == .accept ? "Accept" : "Remove", title: entry.title ?? "Proposal",
                    outcome: entry.state == .confirmed ? Phase.sent.notice : entry.state == .cancelled ? "Dismissed" : Phase.unconfirmed.notice,
                    time: entry.createdAt, retry: entry.kind == .accept && entry.state == .unknown ? { [weak self] in self?.checkConversation(entry.requestID) } : nil)
                guard entry.kind == .accept else { continue } // Legacy Remove records are history only.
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
            dismissedRequests = accepted
            journalError = nil
        } catch {
            activity.record(id: "journal-error", kind: "Accept", title: "Pulsar journal", outcome: "Journal unavailable", retry: { [weak self] in self?.restore() })
            journalError = "Couldn't read or save the Pulsar journal. Repair the journal and choose Retry journal; uncertain sends remain locked." }
    }
    func canAccept(_ id: String) -> Bool {
        journalError == nil && !accepted.contains(id) && (phases[id] == nil || phases[id] == .notAttempted)
    }
    private func persist(_ entry: AcceptJournal.Entry) throws {
        do { try journal.append(entry); entries[entry.id] = entry }
        catch { journalError = "Couldn't save the Pulsar journal. No further sends are allowed until it is repaired."; throw error }
    }

    /// Only explicit Accept activations can queue an Accept submission.
    func accept(_ action: AcceptedAction) {
        guard !action.context.suggestedReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        enqueue(action.context, itemID: action.requestID, hash: action.hash)
    }

    @discardableResult
    private func enqueue(_ context: SessionContext, itemID: String, hash: String) -> Bool {
        guard canAccept(itemID),
              !entries.values.contains(where: { $0.actionHash == hash && $0.state != .cancelled }) else { return false }
        let destination = deliver == nil ? ChiefOfStaffWebModel.shared.sessionURL : URL(string: "https://claude.ai/code/session_fixture")!
        guard ChiefOfStaffWebModel.isClaude(destination), destination.path.hasPrefix("/code/") else {
            phases[itemID] = .notAttempted
            activity.record(kind: "Accept", title: context.title, outcome: Phase.notAttempted.notice, retry: { [weak self] in self?.accept(AcceptedAction(requestID: itemID, context: context)) })
            return false
        }
        let nonce = UUID().uuidString.lowercased()
        var entry = AcceptJournal.Entry(id: UUID().uuidString, requestID: itemID, actionHash: hash,
            nonce: nonce, destination: destination.absoluteString, payloadDigest: AcceptJournal.digest(Self.acceptedText(context, nonce: nonce)), title: context.title, state: .queued)
        do { try persist(entry) } catch {
            phases[itemID] = .persistenceFailed
            activity.record(kind: "Accept", title: context.title, outcome: Phase.persistenceFailed.notice, retry: { [weak self] in self?.restore() })
            return false
        }
        phases[itemID] = .sending
        activity.record(id: entry.id, kind: "Accept", title: context.title, outcome: Phase.sending.notice)
        taskNonces[itemID] = nonce
        pending[itemID] = Task { [weak self] in
            guard let self else { return }
            defer { if self.taskNonces[itemID] == nonce { self.pending[itemID] = nil; self.taskNonces[itemID] = nil } }
            do {
                try await self.delay(.zero)
                guard !Task.isCancelled, self.taskNonces[itemID] == nonce else { return }
                try await ComposerCoordinator.shared.acquire()
            } catch { return }
            defer { ComposerCoordinator.shared.release() }
            guard !Task.isCancelled, self.phases[itemID] == .sending, self.taskNonces[itemID] == nonce, self.journalError == nil else { return }
            let boundary: (String) throws -> Void = { destination in
                guard !Task.isCancelled, self.phases[itemID] == .sending, destination == entry.destination else { throw CancellationError() }
                entry.state = .dispatched
                try self.persist(entry) // durable intent before page submission
                self.phases[itemID] = .sending
            }
            let outcome: Delivery
            if let deliver = self.deliver {
                do { try boundary(destination.absoluteString); outcome = await deliver(context, nonce) ? .confirmed : .unknown }
                catch { outcome = .notAttempted }
            } else {
                outcome = await Self.sendAccepted(context, nonce: nonce, destination: destination, beforeDispatch: boundary)
            }
            entry.state = outcome == .confirmed ? .confirmed : outcome == .unknown ? .unknown : .cancelled
            do { try self.persist(entry) } catch {
                self.phases[itemID] = entry.state == .cancelled ? .persistenceFailed : .unconfirmed
                self.activity.record(id: entry.id, kind: "Accept", title: context.title, outcome: self.phases[itemID]!.notice, retry: { [weak self] in self?.restore() })
                return
            }
            switch outcome {
            case .confirmed: self.accepted.insert(itemID); self.phases[itemID] = .sent; self.finishPresentation(itemID)
            case .unknown: self.phases[itemID] = .unconfirmed
            case .notAttempted: self.phases[itemID] = .notAttempted
            }
            let retry: (() -> Void)? = outcome == .confirmed ? nil : outcome == .unknown
                ? { [weak self] in self?.checkConversation(itemID) }
                : { [weak self] in self?.accept(AcceptedAction(requestID: itemID, context: context)) }
            self.activity.record(id: entry.id, kind: "Accept", title: context.title, outcome: self.phases[itemID]!.notice, retry: retry)
        }
        return true
    }
    func checkConversation(_ id: String) {
        guard let entry = entries.values.first(where: { $0.requestID == id && $0.state == .unknown }),
              let url = URL(string: entry.destination), ChiefOfStaffWebModel.isClaude(url), url.path.hasPrefix("/code/") else { return }
        Task {
            defer {
                if self.phases[id] != .sent {
                    self.activity.record(id: entry.id, kind: "Accept", title: entry.title ?? "Proposal", outcome: Phase.unconfirmed.notice,
                                         retry: { [weak self] in self?.checkConversation(id) })
                }
            }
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
                  values?.contains(where: { $0.contains("[pulsar:\(entry.nonce)]") && $0.contains("(via: one-click accept)") }) == true else { return }
            var confirmed = entry; confirmed.state = .confirmed
            do {
                try self.persist(confirmed); self.accepted.insert(id); self.phases[id] = .sent; self.finishPresentation(id)
                self.activity.record(id: entry.id, kind: "Accept", title: entry.title ?? "Proposal", outcome: Phase.sent.notice)
            } catch { self.phases[id] = .unconfirmed }
        }
    }
    func dismissedAt(_ id: String) -> Double? {
        guard dismissedRequests.contains(id) else { return nil }
        return (entries.values.first { $0.requestID == id && $0.state == .confirmed }?
            .createdAt.timeIntervalSince1970 ?? 0) * 1000
    }

    private func finishPresentation(_ id: String) {
        Task { [weak self] in
            try? await SafeSleep.sleep(.milliseconds(1200))
            self?.dismissedRequests.insert(id)
        }
    }

    static func acceptedText(_ context: SessionContext, nonce: String) -> String {
        context.block() + "\n\nAccepted: " + context.suggestedReply + "\n(via: one-click accept) [pulsar:\(nonce)]"
    }
    static func sendAccepted(_ context: SessionContext, nonce: String, destination expectedDestination: URL,
                             beforeDispatch: (String) throws -> Void) async -> Delivery {
        await send(text: acceptedText(context, nonce: nonce), kind: "accept", destination: expectedDestination, beforeDispatch: beforeDispatch)
    }

    static func removedText(_ requests: [MarkDoneQueue.Request], nonce: String) -> String {
        requests.map { request in
            let title = request.title.components(separatedBy: .newlines).joined(separator: " ")
            return "Remove: mark \(title) (\(request.sessionId)) done in the sidebar. Don't archive or delete. (via: one-click remove) [pulsar:\(nonce)]"
        }.joined(separator: "\n")
    }

    /// Called once per three-second batch, after local removal has already succeeded.
    static func sendRemoved(_ requests: [MarkDoneQueue.Request]) async -> Delivery {
        guard !requests.isEmpty else { return .notAttempted }
        do { try await ComposerCoordinator.shared.acquire() } catch { return .notAttempted }
        defer { ComposerCoordinator.shared.release() }
        let destination = ChiefOfStaffWebModel.shared.sessionURL
        let nonce = UUID().uuidString.lowercased()
        return await send(text: removedText(requests, nonce: nonce), kind: "remove", destination: destination, beforeDispatch: { _ in })
    }

    /// Send app-written text (the seat rotation's handover request) to the configured seat,
    /// through the same guarded composer transaction as Accept and Remove.
    static func sendToSeat(_ text: String, kind: String) async -> Delivery {
        do { try await ComposerCoordinator.shared.acquire() } catch { return .notAttempted }
        defer { ComposerCoordinator.shared.release() }
        let destination = ChiefOfStaffWebModel.shared.sessionURL
        return await send(text: text, kind: kind, destination: destination, beforeDispatch: { _ in })
    }

    private static func send(text: String, kind: String, destination expectedDestination: URL,
                             beforeDispatch: (String) throws -> Void) async -> Delivery {
        guard let webView = await ChiefOfStaffWebModel.shared.acceptedWebView(expectedURL: expectedDestination) else {
            log(kind, "page", false); return .notAttempted
        }
        log(kind, "page", true)
        let destination = webView.url
        let generation = ChiefOfStaffWebModel.shared.documentGeneration
        let outcome = await performSubmission(text: text, kind: kind, evaluate: { script in
            guard webView.url == destination, !webView.isLoading,
                  ChiefOfStaffWebModel.shared.documentGeneration == generation else { throw PageChanged.destination }
            return try await webView.evaluateJavaScript(script) ?? NSNull()
        }, beforeDispatch: { try beforeDispatch(destination?.absoluteString ?? "") })
        if outcome != .confirmed {
            // A same-URL SPA rerender can invalidate the guarded transaction. Cleanup still runs
            // against that conversation and only removes the payload owned by this transaction.
            if webView.url == destination {
                let cleared = (try? await webView.evaluateJavaScript(OrchestratorComposer.clear(text))) as? Bool == true
                log(kind, "cleanup", cleared)
            }
        }
        return outcome
    }
    private enum PageChanged: Error { case destination }

    static func submitOnce(_ context: SessionContext, nonce: String,
                           evaluate: (String) async throws -> Any,
                           pause: () async throws -> Void = { try await SafeSleep.sleep(.milliseconds(250)) },
                           now: () -> Date = Date.init) async -> Bool {
        await performSubmission(context, nonce: nonce, evaluate: evaluate, beforeDispatch: {}, pause: pause, now: now) == .confirmed
    }
    static func performSubmission(_ context: SessionContext, nonce: String,
                           evaluate: (String) async throws -> Any,
                           beforeDispatch: () throws -> Void,
                           pause: () async throws -> Void = { try await SafeSleep.sleep(.milliseconds(250)) },
                           now: () -> Date = Date.init) async -> Delivery {
        await performSubmission(text: acceptedText(context, nonce: nonce), kind: "accept", evaluate: evaluate,
                                beforeDispatch: beforeDispatch, pause: pause, now: now)
    }

    static func log(_ kind: String, _ step: String, _ ok: Bool) {
        NSLog("[Pulsar] send %@ step %@ %@", kind, step, ok ? "ok" : "fail")
    }

    static func performSubmission(text: String, kind: String,
                           evaluate: (String) async throws -> Any,
                           beforeDispatch: () throws -> Void,
                           pause: () async throws -> Void = { try await SafeSleep.sleep(.milliseconds(100)) },
                           now: () -> Date = Date.init) async -> Delivery {
        var possibleDispatch = false
        var ownsInsertion = false
        var outcome: Delivery = .notAttempted
        do {
            for attempt in 0...1 {
                ownsInsertion = true
                let inserted = try await evaluate(OrchestratorComposer.insertion(text, requiresEmpty: true, retry: attempt > 0)) as? String
                log(kind, attempt == 0 ? "insert" : "retry-insert", inserted == "inserted")
                ownsInsertion = inserted != "missing" && inserted != "occupied"
                guard inserted == "inserted" else { break }
                if attempt == 0 {
                    try beforeDispatch()
                    log(kind, "intent", true)
                }
                let enabledDeadline = now().addingTimeInterval(1.5)
                var dispatch: String?
                repeat {
                    // Intent is durable before evaluating any script that can click Send.
                    possibleDispatch = true
                    dispatch = try await evaluate(OrchestratorComposer.dispatch(text)) as? String
                    if dispatch != "disabled" { break }
                    try await pause()
                } while now() < enabledDeadline
                log(kind, "dispatch", dispatch == "dispatched")
                guard dispatch == "dispatched" else { break }
                outcome = .unknown
                let deadline = now().addingTimeInterval(2)
                repeat {
                    if try await evaluate(OrchestratorComposer.confirmation(text)) as? Bool == true {
                        log(kind, "confirm", true)
                        return .confirmed
                    }
                    try await pause()
                } while now() < deadline
                log(kind, "confirm", false)
                // Retry only when the original payload is still present, never after it cleared.
                let retained = try await evaluate(OrchestratorComposer.holds(text)) as? Bool == true
                log(kind, "retained", retained)
                if !retained { break }
            }
        } catch {
            log(kind, "transaction", false)
            outcome = possibleDispatch ? .unknown : .notAttempted
        }
        if ownsInsertion {
            let cleared = (try? await evaluate(OrchestratorComposer.clear(text))) as? Bool == true
            log(kind, "clear", cleared)
        }
        return outcome
    }
}
