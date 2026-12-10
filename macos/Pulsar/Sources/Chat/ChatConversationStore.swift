import Foundation

/// Saved conversations: one `ChatConversationRecord` JSON file per conversation in one folder.
/// Production uses `~/Library/Application Support/Pulsar/Chat/Conversations`; tests inject a
/// temporary folder. Writes are atomic. Delete moves the file to the Trash, never removes it.
/// The store never reads `providerState`; it only carries it.
@MainActor
final class ChatConversationStore: ObservableObject {
    /// What the history list shows for one conversation.
    struct Summary: Identifiable, Equatable, Sendable {
        let id: String
        var title: String
        var updatedAt: Date
        var messageCount: Int
        var parentID: String?
    }

    let directory: URL
    private let trash: (URL) throws -> Void
    @Published private(set) var summaries: [Summary] = []
    /// A plain line when the folder cannot be read or written; nil when all is well.
    @Published private(set) var problem: String?
    private var records: [String: ChatConversationRecord] = [:]
    private var loaded = false

    init(directory: URL, trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.directory = directory; self.trash = trash
    }

    nonisolated static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Pulsar/Chat/Conversations", isDirectory: true)
    }

    /// The store the app uses. Under XCTest or UI snapshot mode it is a fresh temporary folder,
    /// so no test or fixture run can write to the real history.
    static func makeDefault() -> ChatConversationStore {
        let isTest = NSClassFromString("XCTestCase") != nil || UISnapshotMode.enabled
        let directory = isTest
            ? FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-chat-history-" + UUID().uuidString, isDirectory: true)
            : defaultDirectory()
        return ChatConversationStore(directory: directory)
    }

    /// Ids become file names, so only letters, digits and dashes are allowed.
    nonisolated static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 80 && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" } && id.unicodeScalars.allSatisfy(\.isASCII)
    }
    func fileURL(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }

    // MARK: Reading

    /// Reads every record in the folder. Unreadable files are skipped and named in `problem`.
    func reload() {
        loaded = true
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            records = [:]; publish(); return
        }
        let decoder = Self.decoder
        var found: [String: ChatConversationRecord] = [:], skipped = 0
        for file in files where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            guard Self.isValidID(id), let data = try? Data(contentsOf: file),
                  let record = try? decoder.decode(ChatConversationRecord.self, from: data), record.id == id else { skipped += 1; continue }
            found[id] = record
        }
        records = found
        problem = skipped == 0 ? nil : skipped == 1 ? "1 saved conversation could not be read." : "\(skipped) saved conversations could not be read."
        publish()
    }

    func load(_ id: String) -> ChatConversationRecord? {
        if !loaded { reload() }
        return records[id]
    }
    var all: [ChatConversationRecord] {
        if !loaded { reload() }
        return records.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: Writing

    func save(_ record: ChatConversationRecord) throws {
        guard Self.isValidID(record.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        if !loaded { reload() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try Self.encoder.encode(record)
        // Data.write(.atomic) writes a temporary file beside the target and renames it over.
        try data.write(to: fileURL(record.id), options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL(record.id).path)
        records[record.id] = record
        publish()
    }

    func rename(_ id: String, to title: String) throws {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, var record = load(id) else { return }
        record.title = String(clean.prefix(200))
        try save(record)
    }

    /// Moves the conversation's file to the Trash, where the user can still recover it.
    func moveToTrash(_ id: String) throws {
        guard Self.isValidID(id) else { return }
        let url = fileURL(id)
        if FileManager.default.fileExists(atPath: url.path) { try trash(url) }
        records.removeValue(forKey: id)
        publish()
    }

    private func publish() {
        summaries = records.values
            .map { Summary(id: $0.id, title: $0.title, updatedAt: $0.updatedAt, messageCount: $0.messages.count, parentID: $0.parentID) }
            .sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
    }

    // MARK: Search

    func search(_ query: String) -> [ChatHistory.Hit] { ChatHistory.search(query, in: all) }

    nonisolated static var encoder: JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
    nonisolated static var decoder: JSONDecoder {
        return JSONDecoder()
    }
}
