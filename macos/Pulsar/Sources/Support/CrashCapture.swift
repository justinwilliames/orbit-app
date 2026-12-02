import Foundation
import Combine

struct CapturedCrash: Codable, Equatable, Sendable {
    let file: String
    let time: Date
    let signal: String
    let exception: String
    let topPulsarFrame: String
    let buildCommit: String

    var signature: String { [signal, exception, topPulsarFrame].filter { !$0.isEmpty }.joined(separator: " · ") }
}

actor CrashCapture {
    private let source: URL
    let destination: URL
    private let fallbackCommit: String

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         fallbackCommit: String = LocalEvents.build) {
        source = home.appendingPathComponent("Library/Logs/DiagnosticReports")
        destination = home.appendingPathComponent(".claude/pulsar/crashes")
        self.fallbackCommit = fallbackCommit
    }

    static func parse(_ data: Data, file: String, fallbackTime: Date, fallbackCommit: String) -> CapturedCrash? {
        // Modern .ips files have a one-line metadata object followed by the report object.
        let split = data.firstIndex(of: 10)
        let whole = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let header = whole ?? split.flatMap { (try? JSONSerialization.jsonObject(with: data[..<$0])) as? [String: Any] } ?? [:]
        let report = whole ?? split.flatMap { (try? JSONSerialization.jsonObject(with: data[data.index(after: $0)...])) as? [String: Any] }
        guard let report else { return nil }
        let exception = report["exception"] as? [String: Any] ?? [:]
        let termination = report["termination"] as? [String: Any] ?? [:]
        let bundle = report["bundleInfo"] as? [String: Any] ?? [:]
        let images = report["usedImages"] as? [[String: Any]] ?? []
        let threads = report["threads"] as? [[String: Any]] ?? []
        let fault = report["faultingThread"] as? Int
        let ordered = threads.enumerated().sorted { a, b in
            let af = a.offset == fault || a.element["triggered"] as? Bool == true
            let bf = b.offset == fault || b.element["triggered"] as? Bool == true
            return af && !bf
        }.map(\.element)
        var top = "unknown"
        outer: for thread in ordered {
            for frame in thread["frames"] as? [[String: Any]] ?? [] {
                let index = frame["imageIndex"] as? Int ?? -1
                let image = images.indices.contains(index) ? images[index] : [:]
                let name = frame["imageName"] as? String ?? image["name"] as? String ?? ""
                guard name == "Pulsar" else { continue }
                top = frame["symbol"] as? String ?? "Pulsar + \(frame["imageOffset"] ?? 0)"
                break outer
            }
        }
        let timeString = report["captureTime"] as? String ?? header["timestamp"] as? String
        let time = timeString.flatMap { value -> Date? in
            let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: value) ?? ISO8601DateFormatter().date(from: value) { return date }
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS Z"
            return formatter.date(from: value)
        } ?? fallbackTime
        return CapturedCrash(file: file, time: time,
            signal: exception["signal"] as? String ?? termination["indicator"] as? String ?? "",
            exception: exception["type"] as? String ?? "",
            topPulsarFrame: top,
            buildCommit: bundle["PulsarGitCommit"] as? String ?? header["PulsarGitCommit"] as? String ?? fallbackCommit)
    }

    func collect() throws -> [CapturedCrash] {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let summary = destination.appendingPathComponent("summary.jsonl")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var records = ((try? Data(contentsOf: summary)) ?? Data()).split(separator: 10)
            .compactMap { try? decoder.decode(CapturedCrash.self, from: Data($0)) }
        var known = Set(records.map(\.file))
        let files = (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where file.lastPathComponent.hasPrefix("Pulsar-") && file.pathExtension == "ips" && !known.contains(file.lastPathComponent) {
            let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date()
            guard let record = Self.parse(try Data(contentsOf: file), file: file.lastPathComponent,
                                           fallbackTime: modified, fallbackCommit: fallbackCommit) else { continue }
            let copy = destination.appendingPathComponent(file.lastPathComponent)
            if !fm.fileExists(atPath: copy.path) { try fm.copyItem(at: file, to: copy) }
            if !fm.fileExists(atPath: summary.path) { fm.createFile(atPath: summary.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: summary)
            do {
                try handle.seekToEnd()
                var line = try encoder.encode(record); line.append(10)
                try handle.write(contentsOf: line); try handle.close()
            } catch { try? handle.close(); throw error }
            LocalEvents.shared.record("crash.import", surface: "app", props: ["signal": record.signal, "exception": record.exception, "stack": record.topPulsarFrame, "buildCommit": record.buildCommit])
            records.append(record); known.insert(record.file)
        }
        let hangs = (try? fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)) ?? []
        for file in hangs where file.lastPathComponent.hasSuffix("-hang.json") && !known.contains(file.lastPathComponent) {
            guard let hang = try? decoder.decode(CapturedHang.self, from: Data(contentsOf: file)) else { continue }
            records.append(CapturedCrash(file: file.lastPathComponent, time: hang.time, signal: "Hang",
                exception: "Main thread stalled", topPulsarFrame: hang.mainThreadStack.first(where: { $0.contains("Pulsar") }) ?? hang.mainThreadStack.first ?? "unknown", buildCommit: hang.buildCommit))
        }
        return records.sorted { $0.time > $1.time }
    }
}

@MainActor
final class CrashCaptureStore: ObservableObject {
    static let shared = CrashCaptureStore()
    @Published private(set) var crashes: [CapturedCrash] = []
    @Published private(set) var updatedAt: Date?
    private let capture = CrashCapture()
    private var timer: Timer?
    var countIn24Hours: Int { crashes.filter { (0..<86_400).contains(Date().timeIntervalSince($0.time)) }.count }
    var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/pulsar/crashes") }
    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }
    func refresh() {
        guard !UISnapshotMode.enabled else { return }
        Task {
            do { crashes = try await capture.collect(); updatedAt = Date() }
            catch { NSLog("[Pulsar] crash capture failed: %@", error.localizedDescription) }
        }
    }
}
