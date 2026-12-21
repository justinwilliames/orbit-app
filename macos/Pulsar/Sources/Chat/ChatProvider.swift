import Foundation

// The provider-neutral boundary of the chat module.
//
// The message list, the composer and conversation history speak only the types in this
// file and `ChatEntry`. Anything specific to one backend (Claude Code's stream-json, its
// session ids, permission control requests) stays behind `ChatProvider`. Today the only
// provider is the Claude Code CLI seat; a second one (an OpenAI-compatible endpoint, a local
// model) adds a conformance here and needs no change to the views.

/// A model a provider can answer with, as the picker shows it.
struct ChatModelOption: Identifiable, Hashable, Codable, Sendable {
    /// The id the provider is called with, for example "opus" or "gpt-4.1".
    let id: String
    /// What the picker shows.
    let label: String
}

/// What a provider can do. Views read this to show or hide controls; they never check
/// which provider is active.
struct ChatProviderCapabilities: Equatable, Sendable {
    /// Image attachments, with the media types accepted.
    var imageTypes: [String] = []
    /// Other file attachments (text, PDF), with the media types accepted.
    var fileTypes: [String] = []
    /// Models the picker offers. Empty hides the picker.
    var models: [ChatModelOption] = []
    /// Reasoning effort levels the picker offers. Empty hides the effort control.
    var efforts: [String] = []
    /// The provider can stop a reply mid-stream.
    var canInterrupt = true
    /// The provider can continue a stored conversation after a restart.
    var canResume = false
    /// The provider can branch a conversation from an earlier message (edit and resend).
    var canBranch = false
    /// The provider runs tools and may ask for permission before one runs.
    var runsTools = false

    var acceptsImages: Bool { !imageTypes.isEmpty }
    var acceptsFiles: Bool { !fileTypes.isEmpty }
}

/// A file sent with a message, in a form any provider can encode.
struct ChatAttachment: Identifiable, Equatable, Codable, Sendable {
    let id: String
    var name: String
    /// For example image/png or application/pdf.
    var mediaType: String
    var data: Data
}

/// One message on its way to a provider.
struct ChatOutgoingMessage: Equatable, Sendable {
    var text: String
    var attachments: [ChatAttachment] = []
    /// A model or effort chosen in the picker for this conversation; nil keeps the default.
    var model: String?
    var effort: String?
}

/// What a provider reports while it answers. Ids are provider-scoped strings.
enum ChatProviderEvent: Equatable, Sendable {
    /// More reply text for the current turn.
    case textDelta(String)
    /// A short, user-facing line about what the reply is doing ("Reading files").
    case activity(String)
    case toolStarted(id: String, summary: String)
    case toolFinished(id: String, detail: String)
    /// The tool ran and failed (a non-zero exit or a failed status). Sent instead of
    /// `toolFinished` for that id; `detail` is the reason and any output.
    case toolFailed(id: String, detail: String)
    /// The provider wants a yes or no before it runs a tool.
    case permissionRequested(id: String, summary: String)
    /// The reply is complete.
    case turnFinished
    /// The turn failed; the text is safe to show the user.
    case failed(String)
    /// Opaque state the provider needs to resume this conversation later
    /// (for Claude Code: the CLI session id). Stored as-is in `ChatConversationRecord`.
    case resumeState([String: String])
}

/// A chat backend. Conformances own their process, socket or HTTP client.
@MainActor
protocol ChatProvider: AnyObject {
    /// Stable id stored with each conversation, for example "claude-code".
    var providerID: String { get }
    /// What the header and history show, for example "Claude Code".
    var displayName: String { get }
    var capabilities: ChatProviderCapabilities { get }
    /// Sends one user message and streams the reply. The stream ends after
    /// `.turnFinished` or `.failed`.
    func send(_ message: ChatOutgoingMessage, resume: [String: String]) throws -> AsyncStream<ChatProviderEvent>
    /// Stops the reply in progress, keeping the conversation. Throws when the request could
    /// not reach the backend (for example a closed pipe); the caller then ends the turn.
    func interrupt() throws
    /// Answers a `.permissionRequested` event.
    func answerPermission(id: String, allow: Bool)
    /// Ends the connection. The next `send` starts or resumes one.
    func stop()
}

/// A conversation as it is stored on disk. Provider-neutral: a second provider reads and
/// writes the same file shape, and the history list never decodes provider state.
struct ChatConversationRecord: Identifiable, Equatable, Codable, Sendable {
    static let schemaVersion = 1
    var schema = ChatConversationRecord.schemaVersion
    let id: String
    var title: String
    var providerID: String
    var model: String?
    var createdAt: Date
    var updatedAt: Date
    var messages: [ChatMessageRecord]
    /// Opaque to everything except the provider that wrote it.
    var providerState: [String: String] = [:]
    /// The conversation this one branched from (edit and resend); nil for a fresh one.
    var parentID: String?
}

/// One stored message. Roles mirror `ChatEntry.Kind` without any provider types.
struct ChatMessageRecord: Identifiable, Equatable, Codable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant, tool, artifact, mission, notice }
    let id: String
    var role: Role
    var text: String
    var detail = ""
    var url: URL?
    /// Attachment names and types only; bytes are not kept in history.
    var attachments: [ChatAttachmentStub] = []
    var createdAt: Date
}

struct ChatAttachmentStub: Equatable, Codable, Sendable {
    var name: String
    var mediaType: String
}

extension ChatMessageRecord.Role {
    init(_ kind: ChatEntry.Kind) {
        switch kind {
        case .user: self = .user
        case .assistant: self = .assistant
        case .tool: self = .tool
        case .artifact: self = .artifact
        case .mission: self = .mission
        case .notice: self = .notice
        }
    }
    var kind: ChatEntry.Kind {
        switch self {
        case .user: .user
        case .assistant: .assistant
        case .tool: .tool
        case .artifact: .artifact
        case .mission: .mission
        case .notice: .notice
        }
    }
}

extension ChatMessageRecord {
    init(_ entry: ChatEntry, at date: Date = Date()) {
        self.init(id: entry.id, role: Role(entry.kind), text: entry.text, detail: entry.detail, url: entry.url,
                  attachments: entry.images.map { ChatAttachmentStub(name: $0.id, mediaType: $0.mediaType) },
                  createdAt: date)
    }
    /// Stored messages come back without image bytes; the row shows the text.
    var entry: ChatEntry {
        ChatEntry(id: id, kind: role.kind, text: text, detail: detail, url: url)
    }
}
