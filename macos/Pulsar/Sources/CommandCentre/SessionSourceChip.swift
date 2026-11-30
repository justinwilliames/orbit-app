import SwiftUI

/// Shared source label; the ref always resolves to the desktop session when known.
struct SessionSourceChip: View {
    let source: SessionSource

    var body: some View {
        Button { SessionLink.open(source.openRef) } label: {
            HStack(spacing: DesignTokens.Space.xs) {
                // The section is extra context; a resolved title without one is still a known source.
                if let section = source.section {
                    Text(section).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                }
                Icon(.squareArrowOutUpRight).foregroundStyle(DesignTokens.textTertiary)
                Text(source.label).fontWeight(source.title == nil ? .regular : .semibold)
                    .lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: DesignTokens.TypeSize.caption))
            .foregroundStyle(source.title == nil || source.isRetired ? DesignTokens.textSecondary : DesignTokens.textPrimary)
            .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xs)
            .background(DesignTokens.raisedSurface, in: Capsule())
            .overlay(Capsule().strokeBorder(DesignTokens.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!SessionLink.canOpen(source.openRef))
        .help(source.section.map { "\($0) · \(source.label)" } ?? source.label)
        .accessibilityLabel(source.section.map { "\($0), \(source.label)" } ?? source.label)
    }
}
