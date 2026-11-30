import AppKit
import SwiftUI

struct Icon: View {
    enum Name: String, CaseIterable {
        case audioLines = "audio-lines"
        case ban = "ban"
        case check = "check"
        case chevronDown = "chevron-down"
        case chevronRight = "chevron-right"
        case circleCheck = "circle-check"
        case circleEqual = "circle-equal"
        case circleHelp = "circle-help"
        case circlePlus = "circle-plus"
        case circleUserRound = "circle-user-round"
        case clipboardCheck = "clipboard-check"
        case gitPullRequest = "git-pull-request"
        case gripVertical = "grip-vertical"
        case listTodo = "list-todo"
        case messagesSquare = "messages-square"
        case panelLeft = "panel-left"
        case rotateCw = "rotate-cw"
        case settings = "settings"
        case squareArrowOutUpRight = "square-arrow-out-up-right"
        case triangleAlert = "triangle-alert"
        case userRound = "user-round"
        case userRoundCheck = "user-round-check"
        case volume2 = "volume-2"
        case volumeX = "volume-x"
    }
    enum Size: CGFloat { case small = 14, medium = 16, large = 20 }

    let name: Name
    var size: Size = .small

    init(_ name: Name, size: Size = .small) {
        self.name = name
        self.size = size
    }

    static func image(_ name: Name) -> NSImage? {
        // SwiftPM runs use Bundle.module; assembled apps lift Icons into Bundle.main.
        guard let url = Bundle.main.url(forResource: name.rawValue, withExtension: "svg", subdirectory: "Icons")
                ?? Bundle.module.url(forResource: name.rawValue, withExtension: "svg", subdirectory: "Icons"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }

    var body: some View {
        Group {
            if let image = Self.image(name) {
                Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
            }
        }
        .frame(width: size.rawValue, height: size.rawValue)
        .accessibilityHidden(true)
    }
}

struct SurfaceLoading: View {
    let message: String
    var body: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            ProgressView().controlSize(.small)
            Text(message).font(.system(size: DesignTokens.TypeSize.caption))
        }
        .foregroundStyle(DesignTokens.textSecondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.surface)
    }
}

struct SurfaceError: View {
    let message: String
    let retry: () -> Void
    var body: some View {
        VStack(spacing: DesignTokens.Space.sm) {
            Text(message).font(.system(size: DesignTokens.TypeSize.body))
                .multilineTextAlignment(.center)
            Button("Retry", action: retry).buttonStyle(.borderless)
        }
        .foregroundStyle(DesignTokens.textSecondary)
        .padding(DesignTokens.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.surface)
    }
}
