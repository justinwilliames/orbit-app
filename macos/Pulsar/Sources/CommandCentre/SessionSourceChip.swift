import SwiftUI

/// Source labels use the same in-app route as session rows.
struct SessionSourceChip: View {
    let source: SessionSource
    var showsTitle = true

    var body: some View {
        EventButton(id: "SessionSourceChip.sessionlink_ask", surface: "SessionSourceChip") { SessionLink.ask(title: source.label, status: source.section ?? "Source for this work", sessionID: source.id) } label: {
            HStack(spacing: DesignTokens.Space.xs) {
                // The section is extra context; a resolved title without one is still a known source.
                if let section = source.section {
                    Text(UserFacingText.line(section)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                }
                AccountNameTag(name: source.account)
                if showsTitle {
                    Text(UserFacingText.line(source.label)).fontWeight(source.title == nil ? .regular : .semibold)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            .font(.system(size: DesignTokens.TypeSize.caption))
            .foregroundStyle(source.title == nil || source.isRetired ? DesignTokens.textSecondary : DesignTokens.textPrimary)
            .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xs)
            .background(DesignTokens.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(DesignTokens.border, lineWidth: 1))
        }
        .buttonStyle(GhostButtonStyle())
        .disabled(!SessionLink.canOpen(source.openRef))
        .help("Ask Orchestrator about " + UserFacingText.line(source.label))
        .accessibilityLabel("Ask Orchestrator about " + UserFacingText.line(source.label))
    }
}

/// Text remains readable by VoiceOver as well as visually on both live surfaces.
struct HeadlessSessionTag: View {
    var body: some View {
        Text("headless").font(.caption2).foregroundStyle(DesignTokens.textSecondary)
            .accessibilityLabel("headless")
    }
}

/// One secondary account label shared by cards, rows, and the native chat header.
struct AccountNameTag: View {
    var name: String?
    var configuredAccountCount: Int? = nil
    static func text(name: String?, accountCount: Int) -> String? {
        guard accountCount > 1 else { return nil }
        return "Account: " + (ClaudeAccount(name ?? "default")?.label ?? "unknown")
    }
    var label: String { ClaudeAccount(name ?? "default")?.label ?? "unknown" }
    var body: some View {
        if let text = Self.text(name: name, accountCount: configuredAccountCount ?? (1 + ((try? ClaudeAccounts().load().accounts.count) ?? 0))) {
            Text(text).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                .accessibilityLabel(text)
        }
    }
}
