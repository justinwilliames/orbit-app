import SwiftUI

/// Shared source label; the ref always resolves to the desktop session when known.
struct SessionSourceChip: View {
    let source: SessionSource

    var body: some View {
        Button { SessionLink.open(source.openRef) } label: {
            HStack(spacing: 4) {
                // The section is extra context; a resolved title without one is still a known source.
                if let section = source.section {
                    Text(section).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(source.label).fontWeight(source.title == nil ? .regular : .semibold)
                    .lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: 11))
            .foregroundStyle(source.title == nil || source.isRetired ? Color.secondary : Color.primary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.primary.opacity(source.title == nil || source.isRetired ? 0.03 : 0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!SessionLink.canOpen(source.openRef))
        .help(source.section.map { "\($0) · \(source.label)" } ?? source.label)
        .accessibilityLabel(source.section.map { "\($0), \(source.label)" } ?? source.label)
    }
}
