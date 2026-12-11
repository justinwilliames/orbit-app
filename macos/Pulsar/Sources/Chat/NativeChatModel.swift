import Foundation
import Combine
import os

struct ChatEntry: Identifiable, Equatable {
    enum Kind { case user, assistant, tool, artifact, mission, notice }
    var id: String = UUID().uuidString
    var kind: Kind
    var text: String
    var detail = ""
    var url: URL?
    var turn: UUID?
    var artifactTitleProvided = false
    /// Images the user sent with this message.
    var images: [ChatImage] = []
}

/// The claude.ai web chat is the default Orchestrator chat; the CLI chat is opt-in.
/// `fallbackKey` keeps its name for existing installs: true (or unset) means claude.ai.
/// The previous beta preference is intentionally ignored.
enum NativeChatSettings {
    static let key = "chat.useNativeBeta" // retained for preference migration/history only
    static let fallbackKey = "chat.claudeWebFallback"
    static let defaultEnabled = false
    static func enabled(in defaults: UserDefaults = UISnapshotMode.defaults) -> Bool {
        !((defaults.object(forKey: fallbackKey) as? Bool) ?? true)
    }
}

@MainActor
final class NativeChatModel: ObservableObject {
    static let shared: NativeChatModel = { let model = NativeChatModel(); model.persistsDraft = true; model.draft = ChatComposerDrafts.restore() ?? ""; return model }() // chat-b
    @Published var draft = "" { didSet { if persistsDraft { ChatComposerDrafts.save(draft) } } } // chat-b
    var persistsDraft = false // chat-b
    @Published var pendingFiles: [ChatFileAttachment] = [] // chat-b
    @Published var attachmentNotice: String? // chat-b
    private(set) var connectedOptions: ChatLaunchOptions? // chat-b
    /// Launch flags owned by the chat's features; they apply when the process next starts.
    @Published var launchOptions = ChatLaunchOptions()
    @Published private(set) var composerFocusRequest = 0
    @Published private(set) var openedLink: ChatOpenedLink?
    /// The transcript. Queued messages sit at the end, after everything the running turn
    /// adds (see `keepQueuedLast`), until they are sent.
    @Published private(set) var entries: [ChatEntry] = [] { didSet { keepQueuedLast() } }
    @Published private(set) var busy = false
    /// Messages typed while a turn runs, oldest first. Each one is already a user row in
    /// `entries` (same id), shown as Queued until it is sent.
    private var queue: [ChatQueuedMessage] = []
    /// The user rows that are waiting to send, in send order. The thread marks them Queued.
    @Published private(set) var queuedEntryIDs: [String] = []
    /// The queued messages' text, oldest first.
    var queued: [String] { queue.map(\.text) }
    /// Set by `interrupt()` until the turn ends: the CLI then reports the stopped turn as an
    /// error result (`error_during_execution`), which is not a failure here.
    private var interrupting = false
    /// Images waiting in the composer strip; they go with the next send.
    @Published private(set) var pendingImages: [ChatImage] = []
    @Published private(set) var status = "Ready"
    @Published private(set) var phoneURL: URL?
    /// The header's status slot. The CLI process has no phone link, so it names the account.
    var headerLine: String { usesPhoneTransport ? UserFacingText.line(remoteControlStatus) : "CLI chat · " + account.label }
    var usesPhoneTransport: Bool { injectedTransport && transport is ChatRemoteTransport }
    var transportDiagnostic: String { remoteControlStatus == "Phone access unavailable" ? "Phone transport unavailable; chat uses stream-json fallback." : remoteControlStatus }
    @Published private(set) var remoteControlStatus = "Connecting phone access…"
    @Published private(set) var sessionID: String?
    @Published private(set) var tools: [String] = []
    /// Claude Code's slash commands and skills from its last `system/init`, without the
    /// ones that only work in a terminal. Empty until the first reply of a process.
    @Published private(set) var cliCommandNames: [String] = []
    private(set) var cliSkillNames: Set<String> = []
    /// The Claude Code commands the slash menu offers. Before the CLI has reported its own,
    /// a short known list stands in, so /compact and /context are findable from the start.
    var cliSlashCommands: [ChatSlashCommand] {
        guard provider is ClaudeCodeProvider else { return [] }
        return ChatSlashCommand.cli(cliCommandNames.isEmpty ? ChatSlashCommand.cliFallback : cliCommandNames, skills: cliSkillNames)
    }
    @Published private(set) var firstEventMilliseconds: Double?
    @Published private(set) var firstGlyphMilliseconds: Double?
    @Published private(set) var renderGeneration = UUID()
    @Published private(set) var account: ClaudeAccount = .default
    @Published private(set) var waitingForUsageReset = false
    /// What the reply is doing right now (Sending, Thinking, a tool in plain words).
    /// Nil while reply text streams and when idle. The chat shows it in the reply bubble.
    @Published private(set) var activity: String?
    // MARK: History and provider (worker c)
    /// The Claude Code adapter. It owns the transport; the model still reads the transport's
    /// raw events for rendering (see ClaudeCodeProvider.swift).
    private let claude: ClaudeCodeProvider
    /// The provider-neutral view of the backend: capabilities, interrupt, stop.
    var provider: any ChatProvider { claude }
    /// What the backend can do. The provider decides; tests may override it.
    var capabilities: ChatProviderCapabilities {
        get { capabilitiesOverride ?? provider.capabilities }
        set { capabilitiesOverride = newValue }
    }
    private var capabilitiesOverride: ChatProviderCapabilities?
    private var transport: any ChatTransport {
        get { claude.transport }
        set { claude.transport = newValue }
    }
    /// Saved conversations; nil turns persistence off.
    let conversations: ChatConversationStore?
    /// The saved conversation on screen; nil until the first completed turn saves it.
    @Published private(set) var conversationID: String?
    /// The conversation this one branched from (edit and resend).
    @Published private(set) var parentConversationID: String?
    /// The history list is open (an overlay when narrow, a sidebar when wide).
    @Published var historyVisible = false
    /// The text in the history search field; kept while the list closes and opens.
    @Published var historySearch = ""
    /// Asks the transcript to scroll to one message (a search result).
    @Published private(set) var scrollRequest: ChatScrollRequest?
    private var conversationCreatedAt: Date?
    private var messageDates: [String: Date] = [:]
    /// The newest assistant message id the CLI reported: the fork point for the next message.
    private var lastAssistantUUID: String?
    /// Per user message: the assistant message id it followed (for edit and resend).
    private var branchAnchors: [String: String] = [:]
    /// While a branch is pending: keep the resumed session only up to this message.
    private var resumeAt: String?
    // MARK: End history and provider
    @Published private(set) var currentModel: String? // chat-d: the model the CLI reported at start, for the header
    @Published private(set) var setupProblem: String? // chat-d: why a send could not start (CLI missing, account unreadable)
    var onTurnFinished: ((String, Bool) -> Void)? // chat-d: reply text and whether the turn ended in error
    var providerName: String { provider.displayName } // chat-d: the header names the provider
    /// The owned working folder of the CLI chat; nil when a test injects a transport.
    private var workspace: ChatWorkspace?
    private var workdir: URL?
    private var exitReason: String?
    private let injectedTransport: Bool
    private let resolve: () -> URL?
    private let cwd: URL
    private let accounts: ClaudeAccounts
    private let overflowRouter: OverflowRouter
    private var lastPrompt: String?
    private var lastImages: [ChatImage] = []
    private var overflowHandled = false
    private let permissionTimeout: UInt64
    private var reader: Task<Void, Never>?
    private var permissionIDs: [String: String] = [:]
    var pendingPermissionCount: Int { permissionIDs.count }
    private let permissions: PermissionCenter
    private var processSessionID = UUID().uuidString
    private var decoder = ChatJSONLines()
    private var connected = false
    private var transcriptDecoder = ChatJSONLines()
    private var transcriptUUIDs: Set<String> = []
    private var completedTranscriptTurns: Set<String> = []
    private var transcriptTurn: String?
    private var pendingUser: String?
    /// The row shown the moment the user sends; the CLI's own echo of it takes the row over.
    private var optimisticUserID: String?
    /// The prompt of a send that failed; the chat offers Retry while this is set.
    @Published private(set) var failedPrompt: String?
    private var failedImages: [ChatImage] = []
    private var usesTranscript: Bool { (transport as? ChatRemoteTransport)?.usesTranscript == true }
    private var generation = UUID()
    private var assistantIndex: Int?
    private var turnStart = 0
    private var voiceReply: ((String) -> Void)?
    private var blockTools: [Int: String] = [:]
    private var submittedAt: UInt64?
    private var eventAt: UInt64?
    private let log = OSLog(subsystem: "com.pulsar.app", category: "NativeChat")
    private var signpostID: OSSignpostID?

    init(transport: (any ChatTransport)? = nil, cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
         accounts: ClaudeAccounts = ClaudeAccounts(home: UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser), overflowRouter: OverflowRouter = OverflowRouter(),
         permissionTimeout: UInt64 = 600_000_000_000, permissions: PermissionCenter? = nil, conversations: ChatConversationStore? = nil,
         resolve: @escaping () -> URL? = { ClaudeCLIResolver().resolveBundled() ?? ClaudeCLIResolver().resolve() }) {
        self.claude = ClaudeCodeProvider(transport: transport ?? ChatRemoteTransport(), cwd: cwd, resolve: resolve); self.cwd = cwd
        self.conversations = conversations ?? ChatConversationStore.makeDefault()
        self.accounts = accounts; self.overflowRouter = overflowRouter
        self.injectedTransport = transport != nil
        self.permissions = permissions ?? .shared
        self.permissionTimeout = permissionTimeout; self.resolve = transport != nil ? resolve : Self.cliResolver(snapshot: UISnapshotMode.enabled, resolve) // chat-d: an injected transport launches nothing
        if transport == nil { self.account = (try? accounts.orchestrator()) ?? .default }
    }

    deinit { reader?.cancel() }

    /// UI snapshot runs render fixtures only: they never find, and so never launch, a real Claude CLI.
    /// Each launched `claude -p` would spend usage and appear as a session on the live map.
    nonisolated static func cliResolver(snapshot: Bool, _ resolve: @escaping () -> URL?) -> () -> URL? {
        snapshot ? { nil } : resolve
    }
    func installUISnapshot(_ value: [ChatEntry], phoneUnavailable: Bool = false) {
        precondition(UISnapshotMode.enabled)
        newConversation()
        entries = value; status = "Ready"; draft = ""; busy = false
        if phoneUnavailable { remoteControlStatus = "Phone access unavailable" }
    }
    func openLink(_ url: URL, title: String = "Artifact") {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        openedLink = ChatOpenedLink(url: url, title: title)
    }
    func closeLink() { openedLink = nil }
    func artifactPageLoaded(_ url: URL, title: String?) {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return }
        if let index = entries.firstIndex(where: { $0.kind == .artifact && $0.url == url && !$0.artifactTitleProvided }) {
            entries[index].text = String(title.prefix(200))
        }
    }
    func stage(_ context: String) {
        draft = draft.isEmpty ? context : draft + "\n\n" + context
    }
    /// Puts the cursor in the composer, e.g. after Missions staged a draft.
    func focusComposer() { openedLink = nil; composerFocusRequest += 1 }
    /// Missions may use only the existing connection to this exact conversation.
    func ownsMissionTarget(_ target: InboxAsk.Target) -> Bool {
        connected && sessionID != nil && (sessionID == target.cli_session_id || sessionID == target.session_local_id)
    }
    func sendMissionAnswer(_ text: String, to target: InboxAsk.Target) throws -> Bool {
        guard ownsMissionTarget(target) else { return false }
        guard !busy, permissionIDs.isEmpty, !waitingForUsageReset else {
            throw InboxOutbox.Failure("The session is busy or waiting for permission. Try sending again when it is ready.")
        }
        submit(text)
        guard busy else { throw InboxOutbox.Failure("The session input could not be written") }
        return true
    }
    func sendDraft() {
        guard let text = takeDraftWithFiles() else { return } // chat-b
        let images = pendingImages
        guard !text.isEmpty || !images.isEmpty else { return }
        draft = ""; pendingImages = []
        // An edited message with no new images branches the conversation at that message.
        if let editing = editingEntryID {
            editingEntryID = nil
            if images.isEmpty, !busy, editAndResend(entryID: editing, text: text) { return }
        }
        if busy { enqueue(text, images: images, voiceReply: nil); return }
        submit(text, images: images)
    }
    /// Adds images to the composer strip, at most ChatImageAttach.maxCount per message.
    func attach(_ images: [ChatImage]) {
        let room = ChatImageAttach.maxCount - pendingImages.count
        pendingImages += images.prefix(max(0, room))
        if images.count > room { status = "At most \(ChatImageAttach.maxCount) images per message." }
    }
    func removeImage(_ id: String) { pendingImages.removeAll { $0.id == id } }
    var attachmentsFolder: URL { (workdir ?? ChatWorkspace(home: accounts.home, account: account).directory).appendingPathComponent("attachments", isDirectory: true) } // chat-b
    func stageVoiceText(_ text: String, reply: @escaping (String) -> Void) {
        VoiceInputLog.event("native composer staged for review")
        stage(text)
        openedLink = nil
        composerFocusRequest += 1
    }
    func sendVoiceText(_ text: String, reply: @escaping (String) -> Void) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if busy { enqueue(text, images: [], voiceReply: reply); return }
        submit(text, voiceReply: reply)
    }
    /// Sends the failed prompt again. Its row is still in the chat, so none is added.
    func retry() {
        guard let text = failedPrompt, !busy else { return }
        submit(text, images: failedImages, echo: false)
    }
    /// Sends a sent message's text and images again as a new turn; the earlier reply stays. // chat-a
    func resend(_ entryID: String) { // chat-a
        guard !busy, let row = entries.first(where: { $0.id == entryID && $0.kind == .user }) else { return } // chat-a
        submit(row.text, images: row.images) // chat-a
    } // chat-a
    /// Puts a sent message back in the composer to change and send again; earlier replies stay. // chat-a
    func edit(_ entryID: String) { // chat-a
        if queuedEntryIDs.contains(entryID) { editQueued(entryID); return }
        guard let row = entries.first(where: { $0.id == entryID && $0.kind == .user }) else { return } // chat-a
        restage(row.text, row.images); editingEntryID = entryID
        status = "Editing a sent message. Sending starts a branch from there; the original stays in history."
        focusComposer() // chat-a
    } // chat-a
    /// The sent message the composer is editing. The next send branches from it (editAndResend).
    @Published private(set) var editingEntryID: String?
    /// A message that cannot go yet returns to the composer, images included.
    private func restage(_ text: String, _ images: [ChatImage]) {
        if !text.isEmpty { stage(text) }
        pendingImages = images + pendingImages.filter { pending in !images.contains(pending) }
    }
    /// `row`: the id of a user row already in the thread (a queued message being sent).
    private func submit(_ text: String, images: [ChatImage] = [], voiceReply: ((String) -> Void)? = nil, echo: Bool = true, row existingRow: String? = nil) {
        guard !waitingForUsageReset else { restage(text, images); return }
        if connected, connectedOptions != launchOptions { transport.stop(); reader?.cancel(); reader = nil; generation = UUID(); connected = false } // chat-b
        if !connected && !injectedTransport {
            do {
                let selected = try accounts.orchestrator()
                if selected != account { changeAccount(selected) }
                try prepareProcess()
            } catch { status = "Check the workspace account in Settings."; setupProblem = status; restage(text, images); return } // chat-d
        }
        guard let executable = resolve() else { status = "Install Claude Code in Settings."; setupProblem = status; restage(text, images); return } // chat-d
        setupProblem = nil // chat-d
        self.voiceReply = voiceReply; turnStart = entries.count
        pendingUser = text; lastPrompt = text; lastImages = images; overflowHandled = false
        failedPrompt = nil; failedImages = []; interrupting = false
        if let existingRow {
            optimisticUserID = existingRow
            if let anchor = lastAssistantUUID { branchAnchors[existingRow] = anchor } // history: fork point
        }
        // The sender sees their message at once, whatever the transport and before Claude answers.
        if echo {
            let row = ChatEntry(kind: .user, text: text, images: images)
            optimisticUserID = row.id
            if let anchor = lastAssistantUUID { branchAnchors[row.id] = anchor } // history: fork point
            entries.append(row)
            addArtifacts(text)
        }
        busy = true; status = "Working · Esc to interrupt"; activity = "Sending"
        assistantIndex = nil; blockTools = [:]
        submittedAt = DispatchTime.now().uptimeNanoseconds; eventAt = nil
        firstEventMilliseconds = nil; firstGlyphMilliseconds = nil; renderGeneration = UUID()
        signpostID = OSSignpostID(log: log)
        if let id = signpostID { os_signpost(.begin, log: log, name: "ChatSubmitToFirstEvent", signpostID: id) }
        do {
            if !connected { try connect(executable) }
            try transport.write(ChatWire.user(text, images: images))
        } catch { fail("Couldn’t start or write to Claude Code. Check your connection in Settings.") }
    }

    /// Production chat: one `claude -p` stream-json process in the owned folder. It answers
    /// in about a second once warm; Remote Control needs the interactive CLI, so it is off here.
    private func prepareProcess() throws {
        let selected = try accounts.orchestrator()
        if selected != account { changeAccount(selected) }
        let workspace = ChatWorkspace(home: accounts.home, account: account)
        workdir = try workspace.prepare()
        self.workspace = workspace
        transport = ChatProcessTransport(environment: account.environment(home: accounts.home))
    }

    /// Starts the CLI before the first send, so a message only waits for Claude, not start-up.
    func warm() {
        guard !connected, !injectedTransport, !busy, !waitingForUsageReset, NativeChatSettings.enabled() else { return }
        guard (try? prepareProcess()) != nil, let executable = resolve() else { return }
        do { try connect(executable) } catch { disconnect() }
    }

    private func connect(_ executable: URL) throws {
        decoder = ChatJSONLines(); transcriptDecoder = ChatJSONLines(); generation = UUID(); exitReason = nil
        phoneURL = nil
        remoteControlStatus = transport is ChatRemoteTransport ? "Connecting phone access…" : workspace != nil ? "CLI chat · separate from Pulsar" : "Phone access unavailable"
        let token = generation
        let directory = workdir ?? cwd
        // A session the CLI already created must be resumed: reusing --session-id exits 1.
        let existing = sessionID ?? workspace.flatMap { FileManager.default.fileExists(atPath: $0.transcript(session: processSessionID).path) ? processSessionID : nil }
        let arguments = ClaudeCodeProvider.arguments(resume: existing, session: processSessionID, cwd: directory, options: launchOptions, resumeAt: resumeAt)
        let stream = try transport.start(executable: executable, arguments: arguments, cwd: directory)
        connected = true
        connectedOptions = launchOptions // chat-b
        reader = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                switch event {
                case .usageLimit: self.usageLimit()
                case .bytes(let data): self.receive(data)
                case .exited(let code): self.exited(code)
                case .writeFailed: self.fail("Claude Code I/O failed. Send a message to resume.")
                case .session(let id): self.sessionID = id
                case .remoteControl(let url): self.phoneURL = url; self.remoteControlStatus = "On your phone"
                case .fallback:
                    self.phoneURL = nil; self.remoteControlStatus = "Phone access unavailable"
                    self.pendingUser = nil
                case .transcript(let data): self.receiveTranscript(data)
                case .failed(let reason): self.exitReason = reason
                }
            }
        }
    }

    func receive(_ data: Data) {
        do { for object in try decoder.append(data) { consume(object) } }
        catch { fail("Claude sent an invalid or oversized stream. Try again in Pulsar.") }
    }
    func receiveTranscript(_ data: Data) {
        do {
            for object in try transcriptDecoder.append(data) {
                if ClaudeUsageLimit.isLimit(object) { usageLimit(object); return }
                if let id = object["sessionId"] as? String { sessionID = id }
                if object["type"] as? String == "system", object["subtype"] as? String == "turn_duration" {
                    let serialized = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
                    let key = object["uuid"] as? String ?? String(decoding: serialized, as: UTF8.self)
                    if transcriptUUIDs.insert(key).inserted { completeTranscriptTurn() }
                    continue
                }
                if object["type"] as? String == "system", object["subtype"] as? String == "compact_boundary" {
                    // A compaction: one quiet line. A manual /compact has no other end-of-turn record.
                    guard let uuid = object["uuid"] as? String, transcriptUUIDs.insert(uuid).inserted else { continue }
                    entries.append(ChatEntry(id: uuid, kind: .notice, text: Self.compactedNotice))
                    let metadata = object["compactMetadata"] as? [String: Any]
                    if metadata?["trigger"] as? String == "manual" { completeTranscriptTurn() }
                    continue
                }
                guard let uuid = object["uuid"] as? String,
                      object["isSidechain"] as? Bool != true, object["isMeta"] as? Bool != true,
                      object["isCompactSummary"] as? Bool != true, // the summary is for Claude, not a message from the person
                      let message = object["message"] as? [String: Any] else { continue }
                let isNew = transcriptUUIDs.insert(uuid).inserted
                let type = object["type"] as? String
                let blocks = message["content"] as? [[String: Any]] ?? []
                var text = message["content"] as? String ?? blocks.compactMap {
                    $0["type"] as? String == "text" ? $0["text"] as? String : nil
                }.joined(separator: "\n")
                // A slash command Claude Code ran itself: show the command as typed and its output as the reply.
                let local = type == "user" ? Self.localCommandRecord(text) : nil
                if case .command(let line)? = local { text = line }
                if case .output(let output)? = local {
                    if isNew, !output.isEmpty {
                        firstEvent()
                        entries.append(ChatEntry(id: uuid, kind: .assistant, text: output, turn: renderGeneration))
                    }
                    if isNew { completeTranscriptTurn() }
                    continue
                }
                if !isNew {
                    // Some CLI versions append revisions with the same UUID.
                    // Reconcile the row without duplicating tools/results or turns.
                    if let index = entries.firstIndex(where: { $0.id == uuid }), !text.isEmpty { entries[index].text = text; addArtifacts(text) }
                    if type == "assistant", message["stop_reason"] as? String == "end_turn" { completeTranscriptTurn() }
                    continue
                }
                if type == "user" {
                    if Self.isInterruptMarker(text) {
                        // The CLI's note that the turn was stopped is not a message; it ends the turn.
                        if interrupting { completeTranscriptTurn() }
                        continue
                    }
                    if !text.isEmpty {
                        if let id = optimisticUserID, let index = entries.firstIndex(where: { $0.id == id }),
                           Self.same(entries[index].text, text) {
                            // The CLI's record of the message already on screen: one row, now with the CLI's id.
                            entries[index].id = uuid; optimisticUserID = nil
                            if let anchor = branchAnchors.removeValue(forKey: id) { branchAnchors[uuid] = anchor } // history
                        } else {
                            entries.append(ChatEntry(id: uuid, kind: .user, text: text))
                            addArtifacts(text)
                        }
                        transcriptTurn = uuid
                        pendingUser = nil; busy = true; status = "Working · Esc to interrupt"
                    }
                    for block in blocks where block["type"] as? String == "tool_result" { toolResult(block) }
                } else if type == "assistant" {
                    assistantIndex = nil; lastAssistantUUID = uuid // history: fork point
                    if !text.isEmpty {
                        activity = nil
                        firstEvent()
                        entries.append(ChatEntry(id: uuid, kind: .assistant, text: text, turn: renderGeneration))
                        addArtifacts(text)
                    }
                    for block in blocks where block["type"] as? String == "tool_use" { tool(block) }
                    if message["stop_reason"] as? String == "end_turn" { completeTranscriptTurn() }
                }
            }
        } catch { fail("Claude’s transcript could not be read. Send a message to resume.") }
    }

    private func completeTranscriptTurn() {
        guard let turn = transcriptTurn, completedTranscriptTurns.insert(turn).inserted else { return }
        consume(["type": "result"])
    }

    private func firstEvent() {
        guard busy, eventAt == nil, let submittedAt else { return }
        let now = DispatchTime.now().uptimeNanoseconds; eventAt = now
        firstEventMilliseconds = Double(now - submittedAt) / 1_000_000
        if let id = signpostID {
            os_signpost(.end, log: log, name: "ChatSubmitToFirstEvent", signpostID: id)
            os_signpost(.begin, log: log, name: "ChatFirstEventToGlyph", signpostID: id)
        }
    }
    /// Called by the text renderer after drawing actual text, not onAppear/layout.
    func didDrawGlyph(generation: UUID) {
        guard generation == renderGeneration, firstGlyphMilliseconds == nil, let eventAt else { return }
        firstGlyphMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - eventAt) / 1_000_000
        if let id = signpostID { os_signpost(.end, log: log, name: "ChatFirstEventToGlyph", signpostID: id) }
    }
    private func consume(_ object: [String: Any]) {
        if ClaudeUsageLimit.isLimit(object) { usageLimit(object); return }
        let type = object["type"] as? String
        if type == "system", object["subtype"] as? String == "init" {
            sessionID = object["session_id"] as? String ?? sessionID
            // History: a branch has forked once the CLI names its session; a restart resumes the fork.
            if launchOptions.forkSession { launchOptions.forkSession = false; resumeAt = nil }
            tools = object["tools"] as? [String] ?? []
            if let names = object["slash_commands"] as? [String] {
                let terminalOnly = Set(object["terminal_slash_commands"] as? [String] ?? [])
                cliCommandNames = names.filter { !terminalOnly.contains($0) }
                cliSkillNames = Set(object["skills"] as? [String] ?? [])
            }
            currentModel = object["model"] as? String ?? currentModel // chat-d
            if busy { activity = "Thinking" }
        }
        if type == "system", object["subtype"] as? String == "compact_boundary" {
            entries.append(ChatEntry(kind: .notice, text: Self.compactedNotice))
        }
        if type == "stream_event", let event = object["event"] as? [String: Any] {
            firstEvent()
            let index = event["index"] as? Int ?? 0
            switch event["type"] as? String {
            case "message_start": assistantIndex = nil; blockTools = [:]; if busy { activity = "Thinking" }
            case "content_block_start":
                if let block = event["content_block"] as? [String: Any], block["type"] as? String == "tool_use" {
                    tool(block); blockTools[index] = block["id"] as? String
                }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any] {
                    if let text = delta["text"] as? String { appendText(text) }
                    if delta["type"] as? String == "thinking_delta", busy, assistantIndex == nil { activity = "Thinking" }
                    if let partial = delta["partial_json"] as? String, let id = blockTools[index], let row = entries.firstIndex(where: { $0.id == id }) {
                        entries[row].detail += partial
                    }
                }
            case "content_block_stop", "message_stop":
                if let index = assistantIndex { addArtifacts(entries[index].text) }
            default: break
            }
        } else if type == "assistant", let message = object["message"] as? [String: Any] {
            if let uuid = object["uuid"] as? String { lastAssistantUUID = uuid } // history: fork point
            let blocks = message["content"] as? [[String: Any]] ?? []
            let text = message["content"] as? String ?? blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
            if !text.isEmpty {
                firstEvent()
                if let index = assistantIndex { entries[index].text = text; addArtifacts(text) }
                else { appendText(text); addArtifacts(text) }
            }
            for block in blocks where block["type"] as? String == "tool_use" { tool(block) }
        } else if type == "user", let message = object["message"] as? [String: Any] {
            let blocks = message["content"] as? [[String: Any]] ?? []
            addArtifacts(message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n"))
            for block in blocks where block["type"] as? String == "tool_result" { toolResult(block) }
            if busy, blocks.contains(where: { $0["type"] as? String == "tool_result" }) { activity = "Thinking" }
        } else if type == "control_request" {
            permission(object)
        } else if type == "control_cancel_request", let id = object["request_id"] as? String {
            cancelPermission(id)
        } else if type == "result" {
            if let text = object["result"] as? String { addArtifacts(text) }
            sessionID = object["session_id"] as? String ?? sessionID
            // PTY permissions are withdrawn by the transport only when transcript
            // progress follows the menu. Replayed earlier turns cannot cancel a card.
            if !usesTranscript { withdrawPending() }
            guard busy else { return } // A duplicate result must not speak twice.
            let completedReply = entries.dropFirst(turnStart).last { $0.kind == .assistant }?.text ?? ""
            let completion = voiceReply; voiceReply = nil
            // A turn the user stopped ends as an error result; it is a clean stop, not a failure.
            let stopped = interrupting
            let isError = object["is_error"] as? Bool == true && !stopped
            busy = false; activity = nil; interrupting = false
            if !isError, !stopped, !completedReply.isEmpty { completion?(completedReply) }
            onTurnFinished?(completedReply, isError) // chat-d
            status = stopped ? "Stopped" : isError ? "Claude ended the turn with an error." : "Ready"
            assistantIndex = nil
            persistConversation() // history: saved after each completed turn, never per token
            sendNextQueued()
        }
    }
    private func appendText(_ text: String) {
        guard !text.isEmpty else { return }
        activity = nil
        if assistantIndex == nil {
            let row = ChatEntry(kind: .assistant, text: "", turn: renderGeneration)
            // Queued rows stay last, so the new reply is not necessarily the last row.
            entries.append(row); assistantIndex = entries.firstIndex { $0.id == row.id }
        }
        entries[assistantIndex!].text += text
        addArtifacts(entries[assistantIndex!].text, requireTerminator: true)
    }
    private func tool(_ block: [String: Any]) {
        guard let id = block["id"] as? String, let name = block["name"] as? String else { return }
        let input = (try? JSONSerialization.data(withJSONObject: block["input"] ?? [:], options: [.sortedKeys])) ?? Data()
        let detail = String(decoding: input, as: UTF8.self)
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].detail = detail }
        else { entries.append(ChatEntry(id: id, kind: .tool, text: name, detail: detail == "{}" ? "" : detail)) }
        if busy { activity = ChatToolActivity.describe(name: name, input: block["input"] as? [String: Any] ?? [:]) }
        assistantIndex = nil
    }
    private func toolResult(_ block: [String: Any]) {
        guard let id = block["tool_use_id"] as? String else { return }
        let result = ChatArtifactURL.result(block["content"])
        var text = result.text
        let isArtifact = entries.contains { $0.id == id && ($0.text == "Artifact" || $0.text.hasPrefix("Artifact ·")) }
        if Self.artifactURLs(text).isEmpty, block["is_error"] as? Bool != true,
           let url = ChatArtifactURL.resultURL(block["content"], artifactTool: isArtifact) { text += "\n" + url.absoluteString }
        if let index = entries.firstIndex(where: { $0.id == id }) {
            if !entries[index].text.hasSuffix(" · done") && !entries[index].text.hasSuffix(" · failed") {
                entries[index].text += block["is_error"] as? Bool == true ? " · failed" : " · done"
            }
            entries[index].detail += "\n" + text
        }
        addArtifacts(text, title: result.title)
        // A versioned public widget contract: JSON in tool-result text, no executable content.
        if let data = (block["content"] as? String ?? text).data(using: .utf8), let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           value["type"] as? String == "pulsar.mission", value["version"] as? Int == 1, let title = value["title"] as? String {
            entries.append(ChatEntry(kind: .mission, text: String(title.prefix(200)), detail: String((value["status"] as? String ?? "Ready").prefix(200))))
        }
    }
    private func addArtifacts(_ text: String, title: String? = nil, requireTerminator: Bool = false) {
        for url in ChatArtifactURL.detect(text, requireTerminator: requireTerminator) {
            let identity = ChatArtifactURL.identity(url)
            let markdown = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\("# + NSRegularExpression.escapedPattern(for: url.absoluteString) + #"\)"#)
            let match = markdown?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            let linkTitle = match.flatMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
            let discoveredTitle = title ?? linkTitle
            if let index = entries.firstIndex(where: { $0.kind == .artifact && $0.url.flatMap(ChatArtifactURL.identity) == identity }) {
                if let discoveredTitle, title != nil || !entries[index].artifactTitleProvided {
                    entries[index].text = discoveredTitle; entries[index].artifactTitleProvided = true
                }
            } else {
                entries.append(ChatEntry(kind: .artifact, text: discoveredTitle ?? "Artifact", url: url, artifactTitleProvided: discoveredTitle != nil))
            }
        }
    }
    static func artifactURLs(_ text: String) -> [URL] { ChatArtifactURL.detect(text) }
    private func permission(_ object: [String: Any]) {
        guard let id = object["request_id"] as? String, let request = object["request"] as? [String: Any] else { return }
        guard request["subtype"] as? String == "can_use_tool", let tool = request["tool_name"] as? String,
              let input = request["input"] as? [String: Any] else {
            // Fail closed for unsupported permission/control requests.
            try? transport.write(ChatWire.line(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "Unsupported request"]]))
            return
        }
        guard permissionIDs[id] == nil else { return }
        let body: [String: Any] = ["session": sessionID ?? processSessionID, "name": "Pulsar", "cwd": cwd.path, "account": account.name,
                                   "tool_name": tool, "input": input, "can_allow_once": request["can_allow_once"] as? Bool ?? true]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return }
        let token = generation
        let cardID = permissions.enqueue(bodyData, timeout: permissionTimeout) { [weak self] response in
            guard let self, self.connected, self.generation == token else { return }
            self.permissionIDs.removeValue(forKey: id)
            do {
                let answer = try JSONSerialization.jsonObject(with: response)
                try self.transport.write(ChatWire.line(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": answer]]))
            } catch { self.fail("Permission response failed. Claude was stopped safely.") }
        }
        permissionIDs[id] = cardID
    }
    func answer(_ id: String, allow: Bool) {
        guard let cardID = permissionIDs[id] else { return }
        permissions.userClicked(cardID, choice: allow ? .once : .deny)
    }
    private func cancelPermission(_ id: String) {
        if let cardID = permissionIDs.removeValue(forKey: id) { permissions.withdraw(cardID) }
    }
    private func withdrawPending() {
        for id in Array(permissionIDs.keys) { cancelPermission(id) }
    }
    // MARK: Queue internals
    /// Queued rows always come last: a row the running turn adds goes in before them.
    private func keepQueuedLast() {
        guard !queuedEntryIDs.isEmpty else { return }
        let waiting = Set(queuedEntryIDs)
        guard let first = entries.firstIndex(where: { waiting.contains($0.id) }),
              entries[first...].contains(where: { !waiting.contains($0.id) }) else { return }
        let order = Dictionary(uniqueKeysWithValues: queuedEntryIDs.enumerated().map { ($1, $0) })
        let streaming = assistantIndex.flatMap { $0 < entries.count ? entries[$0].id : nil }
        let sent = entries.filter { !waiting.contains($0.id) }
        let queuedRows = entries.filter { waiting.contains($0.id) }.sorted { order[$0.id, default: 0] < order[$1.id, default: 0] }
        entries = sent + queuedRows
        // Positions moved; the streaming reply is found again by id.
        assistantIndex = streaming.flatMap { id in entries.firstIndex { $0.id == id } }
    }
    /// Removes a queued message and its row; nil when it already sent.
    fileprivate func takeQueued(_ id: String) -> ChatQueuedMessage? {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return nil }
        let message = queue.remove(at: index)
        queuedEntryIDs.removeAll { $0 == id }
        entries.removeAll { $0.id == id }
        return message
    }
    /// Sends the oldest queued message; its row stays where it is and becomes a sent message.
    private func sendNextQueued() {
        guard !busy, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        queuedEntryIDs.removeAll { $0 == next.id }
        submit(next.text, images: next.images, voiceReply: next.voiceReply, echo: false, row: next.id)
        // It could not start (setup, usage limit): submit put it back in the composer.
        if !busy, failedPrompt == nil { entries.removeAll { $0.id == next.id } }
    }
    private func dropQueue() {
        let ids = Set(queuedEntryIDs)
        queue = []; queuedEntryIDs = []
        if !ids.isEmpty { entries.removeAll { ids.contains($0.id) } }
    }
    private func restoreQueue(_ messages: [ChatQueuedMessage]) {
        for message in messages where !queue.contains(where: { $0.id == message.id }) {
            queue.append(message); queuedEntryIDs.append(message.id)
            if !entries.contains(where: { $0.id == message.id }) {
                entries.append(ChatEntry(id: message.id, kind: .user, text: message.text, images: message.images))
            }
        }
    }
    /// After a failure the queue cannot send: each message goes back to the composer, in order.
    private func restageQueue() {
        let waiting = queue
        guard !waiting.isEmpty else { return }
        dropQueue()
        let text = waiting.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let images = waiting.flatMap(\.images)
        if !text.isEmpty { stage(text) }
        pendingImages = (pendingImages + images.filter { image in !pendingImages.contains(image) }).prefix(ChatImageAttach.maxCount).map { $0 }
    }

    /// Stops the running turn. The session stays, so the next message continues it, and
    /// queued messages are sent in order once the CLI confirms the stop.
    func interrupt() {
        guard busy else { return }
        voiceReply = nil; withdrawPending(); interrupting = true
        do { try provider.interrupt(); status = "Stopping…"; activity = "Stopping" }
        catch { interrupting = false; fail("Claude was stopped. Send a message to resume.") }
    }
    func disconnect() {
        withdrawPending(); provider.stop(); reader?.cancel(); reader = nil
        generation = UUID(); connected = false; busy = false; activity = nil; interrupting = false; dropQueue(); voiceReply = nil; status = "Paused · send to resume"
        phoneURL = nil; remoteControlStatus = workspace != nil ? "CLI chat · separate from Pulsar" : "Phone access paused"
    }
    /// Explicit Settings selection is the sole account-change path.
    func changeAccount(_ account: ClaudeAccount) {
        guard account != self.account else { return }
        newConversation(); self.account = account; waitingForUsageReset = false
    }
    private func usageLimit(_ object: [String: Any]? = nil) {
        guard !waitingForUsageReset else { return }
        waitingForUsageReset = true
        AccountUsage.recordLimit(account: account.name, object: object, home: accounts.home)
        let message = "Usage limit reached for Claude account \(account.label). Waiting for reset."
        fail(message)
        entries.append(ChatEntry(kind: .notice, text: message))
        if (try? accounts.load().limitAction) == .useOverflow { useOverflow() }
    }
    /// Explicit use is also available when the default action is Wait for reset.
    func useOverflow() {
        guard waitingForUsageReset, !busy else { return }
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !overflowHandled else { return }
        guard let text = prompt.isEmpty ? lastPrompt : prompt else { return }
        let policy: ClaudeAccounts.State
        do { policy = try accounts.load() } catch { status = "Check overflow in Settings. Waiting for reset."; return }
        if !prompt.isEmpty { entries.append(ChatEntry(kind: .user, text: prompt)); draft = "" }
        let work = OverflowWork(prompt: text, cwd: cwd, account: account), token = generation
        busy = true; status = "Checking overflow…"
        reader = Task { [weak self, overflowRouter] in
            let result = await overflowRouter.use(work, order: policy.overflow, action: .useOverflow)
            guard let self, self.generation == token else { return }
            self.busy = false
            if let result {
                self.overflowHandled = true
                self.status = "Overflow · " + result.source.label + (result.succeeded ? " · completed" : " · failed")
                self.entries.append(ChatEntry(kind: result.succeeded ? .assistant : .notice, text: result.output, detail: result.source.label))
            } else { self.status = "No overflow source available. Waiting for reset · " + self.account.label }
        }
    }
    /// Lane R calls this only after the account's usage window resets.
    func usageWindowDidReset() {
        waitingForUsageReset = false
        status = "Ready · \(account.label)"
    }
    func newConversation() {
        editingEntryID = nil
        closeLink()
        pendingFiles = []; attachmentNotice = nil // chat-b
        lastPrompt = nil; overflowHandled = false
        assistantIndex = nil; blockTools = [:]
        decoder = ChatJSONLines(); transcriptDecoder = ChatJSONLines()
        pendingUser = nil; turnStart = 0; optimisticUserID = nil; failedPrompt = nil; failedImages = []; lastImages = []; pendingImages = []
        conversationID = nil; parentConversationID = nil; conversationCreatedAt = nil; messageDates = [:] // history
        lastAssistantUUID = nil; branchAnchors = [:]; resumeAt = nil; launchOptions.forkSession = false; scrollRequest = nil
        disconnect(); sessionID = nil; processSessionID = UUID().uuidString; transcriptUUIDs = []; completedTranscriptTurns = []; transcriptTurn = nil; entries = []; draft = ""; status = waitingForUsageReset ? "Waiting for usage reset · \(account.label)" : "Ready"
    }
    private func exited(_ code: Int32) {
        let wasBusy = busy, reason = exitReason, stopped = interrupting
        let waiting = queue
        disconnect()
        if stopped {
            // The CLI ended with the turn the user stopped. The session id stays, so the next
            // send resumes it; queued messages go now.
            restoreQueue(waiting); status = "Stopped"
            sendNextQueued()
            return
        }
        if !waiting.isEmpty { restoreQueue(waiting); restageQueue() }
        // The turn did not finish: keep the message and offer Retry, wherever the reply got to.
        if wasBusy, let lastPrompt { failedPrompt = lastPrompt; failedImages = lastImages }
        if wasBusy {
            status = decoder.hasRemainder ? "Claude closed an incomplete stream. Send to resume."
                : reason.map(Self.exitReason) ?? "Claude exited (\(code)). Send to resume."
        } else if code != 0, let reason {
            // A failed exit after the turn ended still says why; the session id is kept, so
            // the next send resumes this conversation.
            let line = Self.exitReason(reason)
            status = line + (line.hasSuffix(".") ? "" : ".") + " Send to resume."
        }
    }
    /// The CLI's own words, except where a plainer line says what to do.
    nonisolated static func exitReason(_ reason: String) -> String {
        if reason.contains("--permission-prompt-tool") {
            return "Claude couldn’t reach Orbit’s permission helper. Open Settings and run Set up Claude Code."
        }
        return "Claude stopped: " + reason
    }
    static let compactedNotice = "Conversation compacted"

    /// How Claude Code records a slash command it ran itself in the transcript.
    enum LocalCommandRecord: Equatable {
        /// The command as the person typed it, such as "/model sonnet".
        case command(String)
        /// What the command printed, with Claude Code's wrapper tags removed.
        case output(String)
    }

    static func localCommandRecord(_ text: String) -> LocalCommandRecord? {
        func inner(_ tag: String) -> String? {
            guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
            return String(text[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<command-name>"), let name = inner("command-name"), !name.isEmpty {
            let command = name.hasPrefix("/") ? name : "/" + name
            let args = inner("command-args") ?? ""
            return .command(args.isEmpty ? command : command + " " + args)
        }
        for tag in ["local-command-stdout", "local-command-stderr"] where trimmed.hasPrefix("<\(tag)>") {
            return .output(inner(tag) ?? "")
        }
        return nil
    }

    /// The text the CLI writes into the transcript when a turn is stopped.
    nonisolated static func isInterruptMarker(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Request interrupted by user")
    }
    private static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func fail(_ message: String) {
        // The message stays on screen; Retry sends it again.
        if busy || pendingUser != nil, let lastPrompt { failedPrompt = lastPrompt; failedImages = lastImages }
        // Closing the pipe denies any unanswered request; never retry an approval.
        for id in Array(permissionIDs.keys) { cancelPermission(id) }
        provider.stop(); reader?.cancel(); reader = nil; generation = UUID()
        // Queued messages are never dropped: they go back to the composer to send again.
        restageQueue()
        connected = false; busy = false; activity = nil; interrupting = false; voiceReply = nil; status = message
        phoneURL = nil; remoteControlStatus = workspace != nil ? "CLI chat · separate from Pulsar" : "Phone access stopped"
    }
}

/// A message typed while a turn runs. Its row is in the thread with the same id.
struct ChatQueuedMessage {
    let id: String
    let text: String
    let images: [ChatImage]
    let voiceReply: ((String) -> Void)?
}

// MARK: - Queued messages: shown in the thread, editable and removable until they send
extension NativeChatModel {
    /// Adds the message to the thread now, marked Queued; it sends when the turn ends.
    func enqueue(_ text: String, images: [ChatImage], voiceReply: ((String) -> Void)?) {
        let row = ChatEntry(kind: .user, text: text, images: images)
        queue.append(ChatQueuedMessage(id: row.id, text: text, images: images, voiceReply: voiceReply))
        queuedEntryIDs.append(row.id)
        entries.append(row)
    }
    /// Takes a queued message out of the thread and puts it back in the composer.
    func editQueued(_ id: String) {
        guard let message = takeQueued(id) else { return }
        restage(message.text, message.images)
        status = "Queued message moved back to the composer."
        focusComposer()
    }
    /// Removes a queued message; it is never sent.
    func removeQueued(_ id: String) { _ = takeQueued(id) }
}

/// One request to scroll the transcript to a message; the token makes a repeat request new.
struct ChatScrollRequest: Equatable {
    let entryID: String
    var token = UUID()
}

// MARK: - History: save, open, branch (worker c)
// Provider-neutral except for the resume state, which ClaudeCodeProvider encodes and decodes.
extension NativeChatModel {
    /// Saves the conversation on screen as a ChatConversationRecord. Called after each
    /// completed turn; a conversation with no user message is never saved.
    func persistConversation() {
        guard let store = conversations, entries.contains(where: { $0.kind == .user }) else { return }
        let now = Date()
        if conversationID == nil { conversationID = UUID().uuidString; conversationCreatedAt = now }
        guard let id = conversationID else { return }
        let previous = store.load(id)
        let previousDates = Dictionary((previous?.messages ?? []).map { ($0.id, $0.createdAt) }, uniquingKeysWith: { a, _ in a })
        let queuedIDs = Set(queuedEntryIDs)
        let messages = entries.filter { !queuedIDs.contains($0.id) }.map { entry -> ChatMessageRecord in
            let date = messageDates[entry.id] ?? previousDates[entry.id] ?? now
            messageDates[entry.id] = date
            return ChatMessageRecord(entry, at: date)
        }
        let ids = Set(entries.map(\.id))
        let state = ClaudeResumeState(session: sessionID, account: account.name, lastAssistant: lastAssistantUUID,
                                      anchors: branchAnchors.filter { ids.contains($0.key) }).encoded
        let record = ChatConversationRecord(id: id, title: previous?.title ?? ChatHistory.title(for: messages),
                                            providerID: provider.providerID, model: launchOptions.model,
                                            createdAt: previous?.createdAt ?? conversationCreatedAt ?? now, updatedAt: now,
                                            messages: messages, providerState: state, parentID: parentConversationID)
        do { try store.save(record) } catch { status = "Couldn’t save this conversation to history." }
    }

    /// Opens a saved conversation: its transcript comes back from the record and the next
    /// send resumes the provider's session (`--resume <id>` for Claude Code).
    @discardableResult
    func openConversation(_ id: String, scrollTo messageID: String? = nil) -> Bool {
        guard !busy, let store = conversations, let record = store.load(id) else { return false }
        if id != conversationID {
            newConversation()
            entries = record.messages.map(\.entry)
            messageDates = Dictionary(record.messages.map { ($0.id, $0.createdAt) }, uniquingKeysWith: { a, _ in a })
            conversationID = record.id; parentConversationID = record.parentID; conversationCreatedAt = record.createdAt
            let state = ClaudeResumeState(record.providerState)
            branchAnchors = state.anchors; lastAssistantUUID = state.lastAssistant
            if record.providerID == provider.providerID, state.account == nil || state.account == account.name {
                sessionID = state.session
                status = "Ready"
            } else {
                // A session from another account or provider cannot be resumed here; say so.
                sessionID = nil; branchAnchors = [:]; lastAssistantUUID = nil
                status = "Saved under another account. Your next message starts a new session."
            }
        }
        historyVisible = false
        if let target = messageID ?? entries.last?.id { scrollRequest = ChatScrollRequest(entryID: target) }
        return true
    }

    /// Edit and resend: keeps the transcript before the user message `entryID`, sends `text`
    /// in its place and stores the result as a new conversation that names its parent. The
    /// CLI resumes the parent session with `--fork-session` and `--resume-session-at`, so the
    /// branch keeps the earlier turns and drops the edited one and everything after it.
    @discardableResult
    func editAndResend(entryID: String, text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy, !waitingForUsageReset, pendingPermissionCount == 0,
              let index = entries.firstIndex(where: { $0.id == entryID && $0.kind == .user }) else { return false }
        let isFirst = !entries[..<index].contains { $0.kind == .user }
        let anchor = branchAnchors[entryID]
        guard isFirst || (sessionID != nil && anchor != nil) else {
            status = "This message can’t be edited: Claude didn’t report where it sits in the session."
            return false
        }
        persistConversation()
        let parent = conversationID, parentSession = sessionID
        let kept = Array(entries[..<index])
        let keptIDs = Set(kept.map(\.id))
        let keptAnchors = branchAnchors.filter { keptIDs.contains($0.key) }
        let keptDates = messageDates.filter { keptIDs.contains($0.key) }
        newConversation()
        entries = kept; branchAnchors = keptAnchors; messageDates = keptDates
        parentConversationID = parent; conversationID = UUID().uuidString; conversationCreatedAt = Date()
        if !isFirst, let parentSession, let anchor {
            sessionID = parentSession; launchOptions.forkSession = true; resumeAt = anchor; lastAssistantUUID = anchor
        }
        submit(text)
        return true
    }

    func renameConversation(_ id: String, to title: String) {
        do { try conversations?.rename(id, to: title) } catch { status = "Couldn’t rename this conversation." }
    }

    /// Moves the saved conversation to the Trash. The one on screen becomes a new conversation.
    func trashConversation(_ id: String) {
        guard !(busy && id == conversationID) else { return }
        do {
            try conversations?.moveToTrash(id)
            if id == conversationID { newConversation() }
        } catch { status = "Couldn’t move this conversation to the Trash." }
    }

    /// The saved record for export; nil when the conversation was never saved.
    func exportRecord(_ id: String) -> ChatConversationRecord? { conversations?.load(id) }
}
