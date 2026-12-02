import AppKit
import SwiftUI
import WebKit

/// One download lane for every hosted web surface, including authenticated blob URLs.
@MainActor
final class WebDownloads: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = WebDownloads()
    @Published private(set) var notice: String?
    @Published private(set) var savedURL: URL?
    private let directory: URL
    private var destinations: [ObjectIdentifier: URL] = [:]
    private var metadata: [ObjectIdentifier: [String: Any]] = [:]
    private var active: [ObjectIdentifier: WKDownload] = [:]
    var completed: ((URL) -> Void)?
    init(directory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]) {
        self.directory = directory
    }
    static func wantsDownload(_ action: WKNavigationAction) -> Bool {
        if action.shouldPerformDownload { return true }
        let scheme = action.request.url?.scheme?.lowercased()
        return (scheme == "blob" || scheme == "data") && action.targetFrame?.isMainFrame != false
    }
    static func wantsDownload(_ response: WKNavigationResponse) -> Bool {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        return !response.canShowMIMEType || disposition.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "attachment"
    }
    func accept(_ download: WKDownload, panel: String = "web") {
        metadata[ObjectIdentifier(download)] = ["panel": panel]
        active[ObjectIdentifier(download)] = download
        download.delegate = self
    }
    func destination(filename: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = (filename as NSString).lastPathComponent
        let original = directory.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? "Download" : name)
        var candidate = original
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) || destinations.values.contains(candidate) {
            let ext = original.pathExtension
            candidate = directory.appendingPathComponent(original.deletingPathExtension().lastPathComponent + " (\(suffix))" + (ext.isEmpty ? "" : "." + ext))
            suffix += 1
        }
        return candidate
    }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        metadata[ObjectIdentifier(download), default: [:]]["mime"] = response.mimeType ?? "unknown"
        metadata[ObjectIdentifier(download), default: [:]]["size"] = response.expectedContentLength
        do {
            let url = try destination(filename: suggestedFilename)
            destinations[ObjectIdentifier(download)] = url
            completionHandler(url)
        } catch { failed(download); completionHandler(nil) }
    }
    func downloadDidFinish(_ download: WKDownload) {
        active.removeValue(forKey: ObjectIdentifier(download))
        guard let url = destinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        var props = metadata.removeValue(forKey: ObjectIdentifier(download)) ?? [:]
        props["ok"] = true
        props["size"] = ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? props["size"]
        LocalEvents.shared.record("download", surface: props["panel"] as? String ?? "web", props: props)
        savedURL = url; notice = "Saved to Downloads"
        completed?(url)
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        NSLog("[Pulsar] Download failed: %@", error.localizedDescription)
        failed(download)
    }
    private func failed(_ download: WKDownload) {
        var props = metadata.removeValue(forKey: ObjectIdentifier(download)) ?? [:]; props["ok"] = false
        LocalEvents.shared.record("download", surface: props["panel"] as? String ?? "web", props: props)
        active.removeValue(forKey: ObjectIdentifier(download))
        if let url = destinations.removeValue(forKey: ObjectIdentifier(download)) { try? FileManager.default.removeItem(at: url) }
        savedURL = nil; notice = "Couldn’t save the download. Please try again."
    }
    func dismiss() { notice = nil; savedURL = nil }
    func reveal() { if let savedURL { NSWorkspace.shared.activateFileViewerSelecting([savedURL]) } }
}

struct DownloadToast: View {
    @ObservedObject var downloads: WebDownloads = .shared
    var body: some View {
        if let notice = downloads.notice {
            HStack {
                Text(notice).font(.caption)
                if downloads.savedURL != nil { EventButton(id: "WebDownloads.reveal_in_finder", surface: "WebDownloads", "Reveal in Finder") { downloads.reveal() } }
                EventButton(id: "WebDownloads.downloads_dismiss", surface: "WebDownloads") { downloads.dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Dismiss download notice")
            }.padding(10).background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 8)).padding(12)
        }
    }
}
