import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct UserPhotoSection: View {
    @ObservedObject private var photo = UserPhoto.shared
    @State private var accountPicture: Data?
    @State private var error: String?
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            Text("Your photo").pulsarText(.title)
            HStack(spacing: DesignTokens.Space.lg) {
                UserAvatar(size: 56)
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    HStack {
                        EventButton(id: "UserPhotoSection.choose_image", surface: "settings", "Choose image…", action: chooseImage)
                            .buttonStyle(SecondaryButtonStyle())
                        EventButton(id: "UserPhotoSection.remove", surface: "settings", "Remove") { perform { try photo.remove() } }
                            .buttonStyle(GhostButtonStyle())
                            .disabled(photo.image == nil)
                    }
                    Text("Choose or drop an image here. Saved only on this Mac.")
                        .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                }
            }
            if let accountPicture {
                EventButton(id: "UserPhotoSection.use_my_macos_account_picture", surface: "settings", "Use my macOS account picture") {
                    perform { try photo.setPhoto(data: accountPicture) }
                }
                .buttonStyle(SecondaryButtonStyle())
            }
            if let error {
                Text(UserFacingText.line(error)).pulsarText(.label).foregroundStyle(DesignTokens.danger)
                    .accessibilityLabel("Photo error: " + UserFacingText.line(error))
            }
        }
        .padding(DesignTokens.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CardStyle(selected: targeted))
        .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: $targeted, perform: drop)
        .onAppear {
            photo.reload()
            accountPicture = UserPhoto.macOSAccountPicture()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            photo.reload()
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            load(url)
        }
    }

    private func load(_ url: URL) {
        perform {
            guard url.isFileURL,
                  let type = try url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                  type.conforms(to: .image) else { throw UserPhoto.PhotoError.invalidImage }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try photo.setPhoto(data: Data(contentsOf: url))
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                Task { @MainActor in
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else {
                        error = "Could not read the dropped image."; return
                    }
                    load(url)
                }
            }
            return true
        }
        guard let type = provider.registeredTypeIdentifiers.first(where: {
            UTType($0)?.conforms(to: .image) == true
        }) else { return false }
        // Data representation stays in memory; never ask for a temporary file.
        provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            Task { @MainActor in
                guard let data else { error = "Could not read the dropped image."; return }
                perform { try photo.setPhoto(data: data) }
            }
        }
        return true
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}
