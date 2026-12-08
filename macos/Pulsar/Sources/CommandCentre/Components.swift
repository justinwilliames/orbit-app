import SwiftUI

struct SegmentedNav<Selection: Hashable>: View {
    @Binding var selection: Selection
    let items: [(Selection, String, Int)]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focused: Selection?
    var body: some View {
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                let selected = selection == item.0
                EventButton(id: "Components.selection", surface: "Components") { selection = item.0 } label: {
                    HStack(spacing: DesignTokens.Space.xs) {
                        Text(item.1)
                        Chip(text: item.2 < 0 ? "Unavailable" : "\(item.2)").frame(minWidth: DesignTokens.scaled(36)).opacity(item.2 != 0 ? 1 : 0)
                    }
                    .font(DesignTokens.Typography.system(12, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, DesignTokens.Space.sm)
                    .frame(width: DesignTokens.scaled(148), height: DesignTokens.Layout.controlHeight)
                    .background(selected ? DesignTokens.raised : .clear, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                            .strokeBorder(selected ? DesignTokens.border : .clear)
                    }
                    .overlay(alignment: .bottom) {
                        // Selection remains distinct from AppKit's keyboard focus ring.
                        Rectangle().fill(selected ? DesignTokens.accent : .clear)
                            .frame(height: DesignTokens.Layout.selection)
                            .padding(.horizontal, DesignTokens.Space.sm)
                    }
                }
                .buttonStyle(GhostButtonStyle())
                .focused($focused, equals: item.0)
                .onKeyPress(.leftArrow) { move(-1); return .handled }
                .onKeyPress(.rightArrow) { move(1); return .handled }
                .focusEffectDisabled(true)
                .accessibilityLabel(item.1)
                .accessibilityValue(item.2 < 0 ? "Unavailable" : item.2 > 0 ? "\(item.2) waiting on you" : "")
                .help(item.2 < 0 ? "Missions unavailable — reconnect Claude Code" : item.2 > 0 ? "\(item.2) waiting on you" : item.1)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Areas")
        .fixedSize(horizontal: true, vertical: false)
        .background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .animation(DesignTokens.Motion.animation(reduceMotion: reduceMotion), value: selection)
    }
    private func move(_ offset: Int) {
        guard let index = items.firstIndex(where: { $0.0 == selection }) else { return }
        let next = min(items.count - 1, max(0, index + offset))
        selection = items[next].0; focused = selection
    }
}

private struct ControlButton: View {
    enum Kind { case primary, secondary, ghost }
    let configuration: ButtonStyle.Configuration
    let kind: Kind
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    var body: some View {
        configuration.label
            .font(DesignTokens.Typography.system(12, weight: .medium))
            .padding(.horizontal, DesignTokens.Space.sm)
            .frame(minWidth: DesignTokens.Layout.controlHeight, minHeight: DesignTokens.Layout.controlHeight)
            .foregroundStyle(kind == .primary ? DesignTokens.onPrimary : selected ? DesignTokens.accentText : DesignTokens.text)
            .background(kind == .primary ? DesignTokens.primaryButtonFill : selected ? DesignTokens.accentTint : kind == .secondary || hovered ? DesignTokens.fill : .clear,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .strokeBorder(focused ? DesignTokens.accent : kind == .secondary ? DesignTokens.border : .clear,
                                  lineWidth: focused ? 2 : 1)
            }
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .fill((configuration.isPressed ? DesignTokens.accent : (kind == .primary ? DesignTokens.onPrimary : DesignTokens.text)).opacity(configuration.isPressed ? 0.18 : hovered && enabled ? 0.06 : 0))
                    .allowsHitTesting(false)
            }
            .onHover { hovered = $0 }
            .focusEffectDisabled(true)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(enabled ? 1 : 0.5)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ControlButton(configuration: configuration, kind: .primary) }
}
struct SecondaryButtonStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View { ControlButton(configuration: configuration, kind: .secondary, selected: selected) }
}
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ControlButton(configuration: configuration, kind: .ghost) }
}

/// Compatibility name for existing quiet actions; all use the icon/quiet role.
typealias GhostButtonStyle = IconButtonStyle

struct StatusDot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: DesignTokens.Layout.statusDot, height: DesignTokens.Layout.statusDot).accessibilityHidden(true) }
}
struct Chip: View {
    let text: String
    var status: Color? = nil
    var body: some View {
        HStack(spacing: DesignTokens.Space.xs) {
            if let status { StatusDot(color: status) }
            Text(text).pulsarText(.label).monospacedDigit().lineLimit(1)
        }
        .foregroundStyle(DesignTokens.textSecondary)
        .padding(.horizontal, DesignTokens.Space.sm)
        .padding(.vertical, DesignTokens.Space.xs)
        .background(DesignTokens.fill, in: Capsule())
    }
}

struct CardStyle: ViewModifier {
    var selected = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .background(DesignTokens.cardSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large))
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.large)
                    .strokeBorder(DesignTokens.border)
            }
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.large)
                    .strokeBorder(selected ? DesignTokens.accent : .clear, lineWidth: 2)
            }
            .onHover { hovered = $0 }
            .animation(DesignTokens.Motion.animation(reduceMotion: reduceMotion), value: hovered)
    }
}

struct SkeletonBlock: View {
    var height: CGFloat = 16
    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.small)
            .fill(DesignTokens.fill).frame(height: height).accessibilityHidden(true)
    }
}
struct SkeletonLayout: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
            SkeletonBlock(height: 28).frame(maxWidth: 200)
            ForEach(0..<3) { _ in
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    SkeletonBlock().frame(maxWidth: 320)
                    SkeletonBlock(height: 64)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Space.twenty)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.surface)
        .accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}
struct EmptyState: View {
    let text: String
    let action: () -> Void
    var actionLabel = "Reload"
    var body: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            Text(text).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary)
            EventButton(id: "Components.action", surface: "Components", actionLabel, action: action).buttonStyle(SecondaryButtonStyle())
        }
        .padding(DesignTokens.Space.twenty)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.surface)
    }
}
struct ErrorState: View {
    let text: String
    let retry: () -> Void
    var body: some View { EmptyState(text: text, action: retry, actionLabel: "Retry") }
}

/// Shared local user identity, including the default person glyph.
@MainActor
struct UserAvatar: View {
    let size: CGFloat
    @ObservedObject private var photo = UserPhoto.shared

    var body: some View {
        Group {
            if let image = photo.image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.fill")
                    .resizable().scaledToFit()
                    .foregroundStyle(DesignTokens.accentText)
            }
        }
        .frame(width: size, height: size)
        .clipShape(AvatarShape())
        .overlay { AvatarShape().strokeBorder(DesignTokens.border, lineWidth: FaceGeometry(size: size).ringWidth) }
        .accessibilityLabel("Your photo")
    }
}
