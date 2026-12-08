import AppKit
import SwiftUI

struct AboutView: View {
    private let repositoryURL = URL(string: "https://github.com/justinwilliames/pulsar-by-orbit")!
    private let upstreamURL = URL(string: "https://github.com/tomc98/speak")!
    private let issuesURL = URL(string: "https://github.com/justinwilliames/pulsar-by-orbit/issues")!

    var body: some View {
        VStack(spacing: 18) {
            PulsarMark(size: 72)
                .shadow(color: DesignTokens.shadow.opacity(0.12), radius: 10, y: 6)

            VStack(spacing: 6) {
                Text(AppName.name)
                    .font(.title2.weight(.semibold))

                Text("by Orbit AI")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DesignTokens.textSecondary)

                Text(AgentPresentation.tagline)
                    .font(.subheadline)
                    .foregroundStyle(DesignTokens.textSecondary)

                Text(versionLabel)
                    .font(.caption)
                    .foregroundStyle(DesignTokens.textSecondary)
            }

            VStack(spacing: 10) {
                Text("Spoken updates from Claude Code and Codex. Speech stays on this Mac after the voice download.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(DesignTokens.textSecondary)

                EventLink(id: "AboutView.link1", surface: "AboutView", destination: repositoryURL) {
                    Label("GitHub repository", systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                HStack(spacing: 6) {
                    orbitLogoImage
                        .frame(width: 14, height: 14)
                        .foregroundStyle(DesignTokens.textSecondary)
                    EventLink(id: "AboutView.link2", surface: "AboutView", "Report an issue", destination: issuesURL)
                        .font(.callout)
                }

                HStack(spacing: 4) {
                    Text("Forked from")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.textSecondary)
                    EventLink(id: "AboutView.link3", surface: "AboutView", "speak", destination: upstreamURL)
                        .font(.caption)
                }
            }

            SupportDevelopmentSection(placement: .about)

            Divider()

            Text(copyrightLabel)
                .font(.caption)
                .foregroundStyle(DesignTokens.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .foregroundStyle(DesignTokens.text)
        .tint(DesignTokens.accentText)
        .background(DesignTokens.surface)
        .frame(width: 360)
    }

    /// Original Orbit mark matching the current appearance.
    @ViewBuilder
    private var orbitLogoImage: some View {
        BrandMark(size: 14)
    }

    private var versionLabel: String {
        let version = PulsarAppInfo.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = PulsarAppInfo.object(forInfoDictionaryKey: "CFBundleVersion") as? String

        if let build, build != version {
            return "Version \(version) (\(build))"
        }

        return "Version \(version)"
    }

    private var copyrightLabel: String {
        PulsarAppInfo.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String
            ?? "© 2026 Orbit contributors. Forked from speak (MIT)."
    }
}
