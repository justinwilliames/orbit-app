import Foundation

struct HistoryEntry: Codable, Equatable, Identifiable {
    let id: String
    let voice: String
    let text: String
    let channel: String?
    /// Name of the session the line was spoken from (nil = unattributed, e.g.
    /// entries written before session attribution existed).
    let session: String?
    let timestamp: Double
    let duration: Double?
    let type: String
    let failed: Bool
    let status: String?

    var date: Date { Date(timeIntervalSince1970: timestamp) }

    enum CodingKeys: String, CodingKey {
        case id
        case voice
        case text
        case channel
        case session
        case timestamp
        case duration
        case type
        case failed, status
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.voice = try container.decode(String.self, forKey: .voice)
        self.text = try container.decode(String.self, forKey: .text)
        self.channel = try container.decodeIfPresent(String.self, forKey: .channel)
        self.session = try container.decodeIfPresent(String.self, forKey: .session)
        self.timestamp = try container.decode(Double.self, forKey: .timestamp)
        self.duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        self.type = try container.decodeIfPresent(String.self, forKey: .type) ?? "speak"
        self.failed = try container.decodeIfPresent(Bool.self, forKey: .failed) ?? false
        self.status = try container.decodeIfPresent(String.self, forKey: .status)
    }
}
