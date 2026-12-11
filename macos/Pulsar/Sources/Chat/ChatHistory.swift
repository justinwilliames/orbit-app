import AppKit
import Foundation
import UniformTypeIdentifiers

/// Pure rules for conversation history: titles, day groups, search and Markdown export.
/// Provider-neutral: everything reads `ChatConversationRecord` and never `providerState`.
enum ChatHistory {
    static let untitled = "New conversation"
    static let titleLimit = 60

    // MARK: Title

    /// The first non-empty line of the first user message, spaces collapsed, cut at a word
    /// boundary to about 60 characters with an ellipsis.
    static func title(for messages: [ChatMessageRecord]) -> String {
        guard let text = messages.first(where: { $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.text
        else { return messages.contains { $0.role == .user } ? "Images" : untitled }
        return title(from: text)
    }
    static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        let clean = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty else { return untitled }
        guard clean.count > titleLimit else { return clean }
        let cut = String(clean.prefix(titleLimit))
        let atWord = cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? cut
        let body = atWord.count >= titleLimit / 2 ? atWord : cut
        return body.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters)) + "…"
    }

    // MARK: Day groups

    enum Bucket: String, CaseIterable, Sendable { case today = "Today", yesterday = "Yesterday", lastWeek = "Last 7 days", older = "Older" }
    struct Group<Item>: Identifiable {
        let bucket: Bucket
        var items: [Item]
        var id: String { bucket.rawValue }
    }

    static func bucket(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bucket {
        let today = calendar.startOfDay(for: now)
        let day = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
        switch days {
        case ..<1: return .today
        case 1: return .yesterday
        case 2..<7: return .lastWeek
        default: return .older
        }
    }

    /// Newest first inside each group; empty groups are left out.
    static func groups(_ summaries: [ChatConversationStore.Summary], now: Date = Date(), calendar: Calendar = .current) -> [Group<ChatConversationStore.Summary>] {
        let sorted = summaries.sorted { $0.updatedAt > $1.updatedAt }
        return Bucket.allCases.compactMap { bucket in
            let items = sorted.filter { self.bucket(for: $0.updatedAt, now: now, calendar: calendar) == bucket }
            return items.isEmpty ? nil : Group(bucket: bucket, items: items)
        }
    }

    // MARK: Search

    struct Hit: Identifiable, Equatable, Sendable {
        var id: String { conversationID + "/" + (messageID ?? "title") }
        let conversationID: String
        let title: String
        /// The matching message, so opening the result can scroll to it; nil for a title match.
        let messageID: String?
        let snippet: String
        let score: Int
        let updatedAt: Date
    }

    /// Case- and accent-insensitive. Every word of the query must appear in the conversation.
    /// One hit per conversation. Ranking: title matches first, then more matching messages,
    /// then the newest.
    static func search(_ query: String, in records: [ChatConversationRecord]) -> [Hit] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        func contains(_ text: String, _ word: String) -> Bool { text.range(of: word, options: options) != nil }
        var hits: [Hit] = []
        for record in records {
            let searchable = record.messages.filter { $0.role == .user || $0.role == .assistant }
            let all = record.title + "\n" + searchable.map(\.text).joined(separator: "\n")
            guard words.allSatisfy({ contains(all, $0) }) else { continue }
            let titleWords = words.filter { contains(record.title, $0) }.count
            let matching = searchable.filter { message in words.contains { contains(message.text, $0) } }
            let best = matching.max { a, b in
                words.filter { contains(a.text, $0) }.count < words.filter { contains(b.text, $0) }.count
            }
            let score = titleWords * 100 + (record.title.range(of: query.trimmingCharacters(in: .whitespaces), options: options) != nil ? 50 : 0)
                + min(matching.count, 40)
            let excerpt = best.map { Self.snippet(in: $0.text, around: words) } ?? record.title
            hits.append(Hit(conversationID: record.id, title: record.title, messageID: best?.id, snippet: excerpt, score: score, updatedAt: record.updatedAt))
        }
        return hits.sorted { $0.score == $1.score ? $0.updatedAt > $1.updatedAt : $0.score > $1.score }
    }

    /// About 90 characters around the first matching word, on one line, with ellipses where cut.
    static func snippet(in text: String, around words: [String], width: Int = 90) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard let range = words.compactMap({ flat.range(of: $0, options: options) }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return String(flat.prefix(width))
        }
        let before = flat.distance(from: flat.startIndex, to: range.lowerBound)
        let start = flat.index(flat.startIndex, offsetBy: max(0, before - width / 3))
        let end = flat.index(start, offsetBy: min(width, flat.distance(from: start, to: flat.endIndex)))
        var out = String(flat[start..<end])
        if start > flat.startIndex { out = "…" + out }
        if end < flat.endIndex { out += "…" }
        return out
    }

    // MARK: Markdown export

    /// The whole conversation as Markdown. `assistantName` is the provider's display name.
    static func markdown(_ record: ChatConversationRecord, assistantName: String = "Assistant", exported: Date = Date()) -> String {
        var lines = ["# " + (record.title.isEmpty ? untitled : record.title), "",
                     "_Exported from the Pulsar chat on " + exported.formatted(date: .long, time: .shortened) + "._", ""]
        for message in record.messages {
            switch message.role {
            case .user:
                lines += ["## You", ""]
                if !message.attachments.isEmpty {
                    lines += [message.attachments.count == 1 ? "_(1 attachment)_" : "_(\(message.attachments.count) attachments)_", ""]
                }
                if !message.text.isEmpty { lines += [message.text, ""] }
            case .assistant: lines += ["## " + assistantName, "", message.text, ""]
            case .tool: lines += ["> Tool: " + message.text, ""]
            case .artifact:
                if let url = message.url { lines += ["- Artifact: [" + message.text + "](" + url.absoluteString + ")", ""] }
            case .mission: lines += ["> Mission: " + message.text + (message.detail.isEmpty ? "" : " (" + message.detail + ")"), ""]
            case .notice: lines += ["_" + message.text + "_", ""]
            }
        }
        return lines.joined(separator: "\n")
    }

    /// A file name from the title: letters, digits, spaces and dashes only.
    static func exportFileName(for title: String) -> String {
        let allowed = title.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" ? Character($0) : " " }
        let clean = String(allowed).split(separator: " ").joined(separator: " ").prefix(60)
        return (clean.isEmpty ? "Conversation" : String(clean)) + ".md"
    }

    /// Shows a save panel and writes the Markdown where the user chose. Returns the file, or nil.
    @MainActor @discardableResult
    static func exportWithSavePanel(_ record: ChatConversationRecord, assistantName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = exportFileName(for: record.title)
        panel.message = "Export this conversation as Markdown"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try Data(markdown(record, assistantName: assistantName).utf8).write(to: url, options: .atomic)
            return url
        } catch { return nil }
    }
}
