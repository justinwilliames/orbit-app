import Foundation
import Kokoro
import Observation
import CryptoKit

/// Downloads, verifies and removes the Kokoro model — the thing behind the
/// "Download Kokoro" button in Settings.
///
/// Why this exists rather than `VoiceDownloader` alone: the upstream downloader
/// fetches with no progress reporting and no atomic write. That is fine for a CLI
/// and wrong for a 310MB transfer in a menu-bar app, where the user needs to see
/// movement, be able to cancel, and never end up with a half-file that reads as
/// installed. `VoiceDownloader.defaultBaseURL` is still the single source of truth
/// for WHERE the files come from — only the transfer is reimplemented.
///
/// Files fetched (into Application Support, not Caches — see KokoroVoiceClient):
///   config.json                 ~2 KB
///   kokoro-v1_0.safetensors   ~310 MB
///   voices/<9 cast voices>.npy  ~4.6 MB
@Observable
@MainActor
final class KokoroModelManager {

    static let shared = KokoroModelManager()

    enum Phase: Equatable {
        case notInstalled
        case downloading(fraction: Double)
        case installed
        case failed(String)
    }

    private(set) var phase: Phase = .notInstalled

    /// Bytes we expect to move, for the progress bar. Weights dominate; the exact
    /// total only has to be close enough for the bar to look honest.
    private static let expectedTotalBytes =
        KokoroVoiceClient.expectedWeightsBytes           // model
        + 522_368 * KokoroVoiceClient.requiredVoices.count                                    // 9 cast voices @ 510 KiB
        + 2_351                                          // config.json

    private var task: Task<Void, Never>?
    private var transferBytes = expectedTotalBytes

    private init() {
        phase = KokoroVoiceClient.isInstalled() ? .installed : .notInstalled
    }

    /// Re-derive state from disk. Called when Settings appears, so a download that
    /// completed in a previous launch (or a folder the user deleted by hand) is
    /// reflected rather than remembered.
    func refresh() {
        guard task == nil else { return }   // never stomp an in-flight download
        phase = KokoroVoiceClient.isInstalled() ? .installed : .notInstalled
    }

    var isBusy: Bool { task != nil }

    // MARK: - Download

    func download(files: [String]? = nil) {
        LocalEvents.shared.record("install.start", surface: "voice-model")
        guard task == nil else { return }
        phase = .downloading(fraction: 0)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.runDownload(files: files)
                self.task = nil
                // Trust the same strict check the speak path uses, not "the
                // transfer returned without throwing".
                if KokoroVoiceClient.isInstalled() {
                    LocalEvents.shared.record("install.result", surface: "voice-model", props: ["ok": true])
                    self.phase = .installed
                    KokoroVoiceClient.unload()
                    if let files, !self.pendingUpdates.isEmpty {
                        self.pendingUpdates.removeAll { files.contains($0) }
                        self.updateStatus = self.pendingUpdates.isEmpty
                            ? "Up to date (Kokoro v1.0, \(self.installedVoices.count) voices installed)"
                            : "\(self.pendingUpdates.count) updates available"
                    }
                    KokoroVoiceClient.warm()
                } else {
                    self.phase = .failed("Download finished but the model is incomplete.")
                }
            } catch is CancellationError {
                self.task = nil
                self.phase = KokoroVoiceClient.isInstalled() ? .installed : .notInstalled
            } catch {
                self.task = nil
                LocalEvents.shared.record("install.result", surface: "voice-model", props: ["ok": false])
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private(set) var updateStatus: String?
    private(set) var checkingUpdates = false
    private(set) var pendingUpdates: [String] = []

    nonisolated static var requiredFiles: [String] {
        ["config.json", ConvertedWeightsLayout.modelFileName] + KokoroVoiceClient.requiredVoices.map { "voices/\($0).npy" }
    }
    var installedVoices: [String] { VoiceDownloader.availableVoices.filter { KokoroVoiceClient.isVoiceInstalled($0) } }

    /// Called only by the explicit Settings button. HEAD follows the same repo
    /// URLs as installation. LFS's SHA256 ETag catches same-size replacements;
    /// Content-Length is the fallback for servers without a content hash.
    func checkForUpdates() {
        guard !checkingUpdates, !isBusy else { return }
        checkingUpdates = true
        updateStatus = "Checking…"
        Task {
            do {
                var changed: [String] = []
                let files = Set(Self.requiredFiles + installedVoices.map { "voices/\($0).npy" })
                for file in files.sorted() {
                    var request = URLRequest(url: URL(string: "\(VoiceDownloader.defaultBaseURL)/MLX_GPU/\(file)")!)
                    request.httpMethod = "HEAD"
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    request.timeoutInterval = 30
                    let (_, response) = try await URLSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        throw DownloadError.http((response as? HTTPURLResponse)?.statusCode ?? -1, file)
                    }
                    let rawTag = http.value(forHTTPHeaderField: "x-linked-etag") ?? http.value(forHTTPHeaderField: "etag") ?? ""
                    let hash = rawTag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let size = Int(http.value(forHTTPHeaderField: "x-linked-size") ?? http.value(forHTTPHeaderField: "content-length") ?? "")
                    let local = KokoroVoiceClient.modelDirectory.appendingPathComponent(file)
                    let differs = try await Task.detached(priority: .utility) {
                        try Self.fileChanged(local, remoteSize: size, sha256: hash)
                    }.value
                    if differs { changed.append(file) }
                }
                pendingUpdates = changed
                updateStatus = changed.isEmpty
                    ? "Up to date (Kokoro v1.0, \(installedVoices.count) voices installed)"
                    : "\(changed.count) updates available"
            } catch { updateStatus = "Check failed: " + error.localizedDescription }
            checkingUpdates = false
        }
    }

    nonisolated static func fileChanged(_ url: URL, remoteSize: Int?, sha256: String) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let remoteSize, size != remoteSize { return true }
        if sha256.count == 64, sha256.allSatisfy(\.isHexDigit) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined() != sha256.lowercased()
        }
        guard remoteSize != nil else { throw DownloadError.badURL("Missing remote file size/hash") }
        return false
    }

    func downloadVoice(_ voice: String) {
        guard KokoroVoiceClient.englishVoices.contains(voice) else { return }
        download(files: ["voices/\(voice).npy"])
    }

    nonisolated static func filesForDownload(requested: [String]?, directory: URL) -> [String] {
        if let requested { return requested }
        return requiredFiles.filter { file in
            let url = directory.appendingPathComponent(file)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size < (file == ConvertedWeightsLayout.modelFileName ? KokoroVoiceClient.expectedWeightsBytes : 1)
        }
    }

    private func runDownload(files: [String]?) async throws {
        let dir = KokoroVoiceClient.modelDirectory
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("voices"), withIntermediateDirectories: true)
        var moved = 0
        // Initial installation/retry fetches only missing/truncated files. An
        // update fetches exactly the HEAD comparison's changed file list.
        let selected = Self.filesForDownload(requested: files, directory: dir)
        transferBytes = max(1, selected.reduce(0) { total, file in
            total + (file == ConvertedWeightsLayout.modelFileName ? KokoroVoiceClient.expectedWeightsBytes : file.hasSuffix(".npy") ? 522_368 : 2_351)
        })
        for file in selected {
            try Task.checkCancellation()
            try await fetch("\(VoiceDownloader.defaultBaseURL)/MLX_GPU/\(file)",
                            to: dir.appendingPathComponent(file), movedSoFar: &moved)
        }
    }

    /// Download one file to `destination`, updating `phase` as bytes land.
    ///
    /// Uses a real `URLSessionDownloadTask` (via the async `download(from:delegate:)`),
    /// NOT `URLSession.bytes`. `bytes` is an AsyncSequence of individual UInt8s —
    /// 310 million awaits for the weights file, which is slower than the network by
    /// orders of magnitude. The download task streams to its own temp file and
    /// reports progress through the delegate.
    ///
    /// URLSession hands back a temp file it deletes on return, so the move into
    /// place happens inside this call. A cancelled or failed transfer therefore
    /// never leaves anything at `destination` for `isInstalled()` to miscount.
    private func fetch(_ urlString: String, to destination: URL, movedSoFar: inout Int) async throws {
        guard let url = URL(string: urlString) else {
            throw DownloadError.badURL(urlString)
        }
        let already = movedSoFar
        let progress = DownloadProgressDelegate { [weak self] written in
            Task { @MainActor in
                guard let self else { return }
                self.phase = .downloading(
                    fraction: min(1, Double(already + written) / Double(self.transferBytes)))
            }
        }

        let (tempURL, response) = try await URLSession.shared.download(from: url, delegate: progress)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw DownloadError.http((response as? HTTPURLResponse)?.statusCode ?? -1, urlString)
        }
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: tempURL)
            throw CancellationError()
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: tempURL.path)
        let size = (attrs?[.size] as? Int) ?? 0
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        }
        movedSoFar += size
        phase = .downloading(
            fraction: min(1, Double(movedSoFar) / Double(transferBytes)))
    }

    /// Bridges `URLSessionDownloadTask`'s byte-progress callback to a closure.
    /// `didFinishDownloadingTo` is required by the protocol but unused — the async
    /// `download(from:delegate:)` returns the file itself.
    private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let onProgress: @Sendable (Int) -> Void

        init(onProgress: @escaping @Sendable (Int) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            onProgress(Int(totalBytesWritten))
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}
    }

    // MARK: - Remove

    /// Delete the download and fall back to `say`. Flips the engine too — leaving
    /// `voiceEngine == .kokoro` with no model on disk would mean every line takes
    /// the fallback path forever, which looks like Kokoro simply not working.
    func delete() {
        cancel()
        KokoroVoiceClient.unload()
        try? FileManager.default.removeItem(at: KokoroVoiceClient.modelDirectory)
        // No engine to fall back to: Kokoro is compulsory (the user, 2026-08-14).
        // Deleting the weights makes Pulsar mute until they are downloaded again,
        // and the UI says so rather than quietly swapping in a macOS voice.
        phase = .notInstalled
    }

    /// Bytes on disk, for the Settings subtitle. nil when nothing is installed.
    func installedSize() -> Int64? {
        let dir = KokoroVoiceClient.modelDirectory
        guard let e = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
        var total: Int64 = 0
        for case let url as URL in e {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total > 0 ? total : nil
    }

    enum DownloadError: LocalizedError {
        case badURL(String)
        case http(Int, String)

        var errorDescription: String? {
            switch self {
            case .badURL(let s):      return "Bad download URL: \(s)"
            case .http(let c, let s): return "Download failed (HTTP \(c)): \(s)"
            }
        }
    }
}
