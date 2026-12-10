import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

/// A file waiting in the composer that is not an image. It is sent as a path, not as bytes:
/// when the message goes, the file is copied into the chat's own `attachments/` folder and
/// the message names that copy, so the assistant reads it with its own file tools.
struct ChatFileAttachment: Identifiable, Equatable {
    let id: String
    let url: URL
    let name: String
    let bytes: Int
    init(id: String = UUID().uuidString, url: URL, name: String? = nil, bytes: Int) {
        self.id = id; self.url = url; self.name = name ?? url.lastPathComponent; self.bytes = bytes
    }
    /// "PDF · 120 KB".
    var detail: String {
        let ext = url.pathExtension.uppercased()
        return (ext.isEmpty ? "File" : ext) + " · " + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Picker, drop and paste of any file end here. Images keep their own path (ChatImageAttach,
/// sent inline). Every other file is copied into the workspace at send time and referenced
/// by its path in the message text.
enum ChatAttachFiles {
    /// Files per message, besides images.
    static let maxFiles = 10
    /// Bytes per file. The copy lives in the chat folder; the assistant reads it with its tools.
    static let maxBytes = 20 * 1_024 * 1_024
    static var maxBytesLabel: String { ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file) }

    enum Route: Equatable { case image, file(bytes: Int), refused(String) }

    /// Decided from the file's own bytes and type, never from its name alone.
    static func route(_ url: URL) -> Route {
        guard url.isFileURL else { return .refused("Only files on this Mac can be attached.") }
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentTypeKey])
        if values?.isDirectory == true { return .refused("\(name) is a folder. Attach the files inside it instead.") }
        guard values?.isRegularFile == true else { return .refused("\(name) couldn’t be read.") }
        let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 12)
        } ?? Data()
        if ChatImageAttach.mediaType(of: head) != nil { return .image }
        if values?.contentType?.conforms(to: .image) == true, values?.contentType?.conforms(to: .pdf) != true { return .image }
        let bytes = values?.fileSize ?? 0
        if bytes > maxBytes { return .refused("\(name) is larger than \(maxBytesLabel), the limit for a file in this chat.") }
        return .file(bytes: bytes)
    }

    /// Files on a pasteboard (a Finder copy) that are not images; images go through ChatImageAttach.
    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { route($0) != .image }
    }

    /// The message as sent: what the user typed, then one line per file naming the copy.
    /// Copies are made now, into `folder`; nothing is written when there are no files.
    static func compose(_ text: String, files: [ChatFileAttachment], folder: URL, now: Date = Date()) throws -> String {
        guard !files.isEmpty else { return text }
        try prepare(folder)
        let lines = try files.map { file -> String in
            let copy = try save(file, in: folder, now: now)
            return "[Attached file: \(file.name), \(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)). Read it at \(copy.path)]"
        }.joined(separator: "\n")
        return text.isEmpty ? lines : text + "\n\n" + lines
    }

    /// The attachments folder: created 0700, owned by this user, never a symlink.
    static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw POSIXError(.EPERM) }
    }

    /// A unique name inside the folder; the copy is readable by this user only.
    static func save(_ file: ChatFileAttachment, in folder: URL, now: Date = Date()) throws -> URL {
        let unique = String(UUID().uuidString.prefix(6)).lowercased()
        let destination = folder.appendingPathComponent("\(stamp.string(from: now))-\(unique)-\(safeName(file.name))")
        try FileManager.default.copyItem(at: file.url, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return destination
    }

    /// ASCII letters, digits, dot, dash and underscore; at most 80 characters; never empty.
    static func safeName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        var cleaned = String(name.unicodeScalars.map { allowed.contains($0) && $0.isASCII ? Character($0) : "-" })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 80 {
            let ext = (cleaned as NSString).pathExtension
            cleaned = String(cleaned.prefix(80 - min(ext.count + 1, 20))) + (ext.isEmpty ? "" : "." + ext.prefix(19))
        }
        return cleaned.isEmpty ? "file" : cleaned
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// Drops onto the composer: file URLs route by content, image data goes to the image path.
    @MainActor @discardableResult
    static func drop(_ providers: [NSItemProvider], into model: NativeChatModel) -> Bool {
        var accepted = false
        for provider in providers.prefix(ChatImageAttach.maxCount + maxFiles) {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url = item as? URL ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in model.attachFiles([url]) }
                }
            } else if provider.registeredTypeIdentifiers.contains(where: { UTType($0)?.conforms(to: .image) == true }) {
                accepted = NativeChatView.drop([provider], into: model) || accepted
            }
        }
        return accepted
    }
}

extension NativeChatModel {
    var attachmentCount: Int { pendingImages.count + pendingFiles.count }
    var hasDraftContent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty || !pendingFiles.isEmpty
    }

    /// Picker, drop and Finder paste. Images join the image strip; other files become chips.
    /// The first refusal is said once, under the strip.
    func attachFiles(_ urls: [URL]) {
        var problems: [String] = []
        var images: [ChatImage] = []
        for url in urls {
            switch ChatAttachFiles.route(url) {
            case .image:
                guard capabilities.acceptsImages else { problems.append("This chat can’t take images."); continue }
                if let image = ChatImageAttach.load([url]).first { images.append(image) }
                else { problems.append("\(url.lastPathComponent) couldn’t be read as an image.") }
            case .file(let bytes):
                guard capabilities.acceptsFiles else { problems.append("This chat can’t take files."); continue }
                guard !pendingFiles.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) else { continue }
                guard pendingFiles.count < ChatAttachFiles.maxFiles else {
                    problems.append("At most \(ChatAttachFiles.maxFiles) files per message. Send these, then attach the rest."); continue
                }
                pendingFiles.append(ChatFileAttachment(url: url, bytes: bytes))
            case .refused(let reason): problems.append(reason)
            }
        }
        if !images.isEmpty {
            if pendingImages.count + images.count > ChatImageAttach.maxCount {
                problems.append("At most \(ChatImageAttach.maxCount) images per message.")
            }
            attach(images)
        }
        attachmentNotice = problems.first
    }

    func removeFile(_ id: String) { pendingFiles.removeAll { $0.id == id }; attachmentNotice = nil }

    /// The typed text plus one line per attached file. Copies the files into the chat folder
    /// and clears the chips; nil (with a notice) when a copy fails, keeping everything.
    func takeDraftWithFiles() -> String? {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pendingFiles.isEmpty else { return typed }
        do {
            let text = try ChatAttachFiles.compose(typed, files: pendingFiles, folder: attachmentsFolder)
            pendingFiles = []; attachmentNotice = nil
            return text
        } catch {
            attachmentNotice = "Couldn’t copy a file into the chat folder. Check it still exists, then send again."
            return nil
        }
    }
}

/// Images and files waiting to go with the next message, each with its own remove button.
struct ChatAttachmentStrip: View {
    @ObservedObject var model: NativeChatModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.attachmentCount > 0 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.pendingImages) { image in
                            ZStack(alignment: .topTrailing) {
                                ChatImageThumbnail(image: image, side: 56)
                                ChatRemoveButton(id: "NativeChatView.remove_image", label: "Remove image") { model.removeImage(image.id) }
                            }
                        }
                        ForEach(model.pendingFiles) { file in ChatFileChip(file: file) { model.removeFile(file.id) } }
                    }.padding(.top, 6).padding(.trailing, 6)
                }
                .frame(height: 68)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Self.summary(images: model.pendingImages.count, files: model.pendingFiles.count))
                if !model.pendingFiles.isEmpty {
                    Text("Files are copied into the chat folder and sent as a path; the reply reads them with its tools.")
                        .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let notice = model.attachmentNotice {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(DesignTokens.warning).accessibilityHidden(true)
                    Text(notice).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
        }
    }

    /// "1 image attached", "2 images, 1 file attached".
    static func summary(images: Int, files: Int) -> String {
        var parts: [String] = []
        if images > 0 { parts.append(images == 1 ? "1 image" : "\(images) images") }
        if files > 0 { parts.append(files == 1 ? "1 file" : "\(files) files") }
        return parts.joined(separator: ", ") + " attached"
    }
}

struct ChatFileChip: View {
    let file: ChatFileAttachment
    let remove: () -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 8) {
                Image(systemName: Self.icon(file.url)).font(.system(size: 18)).foregroundStyle(DesignTokens.accentText)
                    .frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(file.detail).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: 220, minHeight: 56, maxHeight: 56, alignment: .leading)
            .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(file.name), \(file.detail), sent as a file path")
            ChatRemoveButton(id: "NativeChatView.remove_file", label: "Remove \(file.name)", action: remove)
        }
    }

    static func icon(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "csv", "tsv", "xlsx", "xls", "numbers": return "tablecells"
        case "doc", "docx", "rtf", "pages", "md", "markdown", "txt", "log": return "doc.text"
        case "json", "xml", "yaml", "yml", "toml", "html", "css", "js", "ts", "tsx", "jsx", "swift", "py", "go", "rs", "rb",
             "java", "kt", "c", "h", "cpp", "m", "sh", "sql": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

struct ChatRemoveButton: View {
    let id: String
    let label: String
    let action: () -> Void
    var body: some View {
        EventButton(id: id, surface: "chat", action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(DesignTokens.textPrimary, DesignTokens.surface)
                .accessibilityHidden(true)
        }
        .buttonStyle(IconButtonStyle())
        .accessibilityLabel(label)
        .offset(x: 5, y: -5)
    }
}
