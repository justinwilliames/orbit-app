import Foundation

/// The existing art has five jaw apertures. Bilabials close, labiodentals narrow,
/// vowels open; the measured envelope still closes every silent interval.
struct SpeechViseme: Codable, Sendable, Equatable {
    let start: Double
    let end: Double
    let aperture: Float
    static func aperture(for phoneme: String) -> Float {
        if "mbp".contains(phoneme), !phoneme.isEmpty { return 0 }
        if "fv".contains(phoneme), !phoneme.isEmpty { return 0.25 }
        if "ɑɐɒæəɛɜɞɪiɔœøʊuʌaeou".contains(phoneme), !phoneme.isEmpty { return 1 }
        return 0.65
    }
}

/// A private RIFF chunk travels with the WAV through phrase-cache/history copies.
/// Older WAVs have no cues and continue to use RMS alone. No sidecar can drift.
enum SpeechAudioMetadata {
    static func write(_ cues: [SpeechViseme], to url: URL) throws {
        guard !cues.isEmpty else { return }
        var data = try Data(contentsOf: url)
        guard data.count >= 12, String(decoding: data.prefix(4), as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return }
        let payload = try JSONEncoder().encode(cues)
        guard payload.count < 4_000_000 else { return }
        data.append(Data("plsr".utf8))
        appendSize(UInt32(payload.count), to: &data)
        data.append(payload)
        if payload.count.isMultiple(of: 2) == false { data.append(0) }
        var length = UInt32(data.count - 8).littleEndian
        withUnsafeBytes(of: &length) { data.replaceSubrange(4..<8, with: $0) }
        try data.write(to: url, options: .atomic)
    }
    static func read(from url: URL) -> [SpeechViseme] {
        guard let data = try? Data(contentsOf: url), data.count >= 12,
              String(decoding: data.prefix(4), as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return [] }
        var cursor = 12
        while cursor + 8 <= data.count {
            let length = (0..<4).reduce(0) { $0 | Int(data[cursor + 4 + $1]) << (8 * $1) }
            let start = cursor + 8
            guard length <= data.count - start else { return [] }
            if String(decoding: data[cursor..<(cursor + 4)], as: UTF8.self) == "plsr" {
                guard length < 4_000_000, let cues = try? JSONDecoder().decode([SpeechViseme].self, from: data[start..<(start + length)]) else { return [] }
                return cues.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.aperture.isFinite && (0...1).contains($0.aperture) }.sorted { $0.start < $1.start }
            }
            cursor = start + length + length % 2
        }
        return []
    }
    private static func appendSize(_ size: UInt32, to data: inout Data) {
        var little = size.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}
