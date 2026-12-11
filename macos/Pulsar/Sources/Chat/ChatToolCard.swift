import AppKit
import SwiftUI

/// The clock tool steps are timed with. Tests and screenshots set it; the app reads the wall clock.
@MainActor
enum ChatToolClock {
    static var now: () -> Date = { Date() }
}

/// One tool call as the chat shows it: what it is doing, on what, and how it went.
/// Built from a transcript row, so a reopened conversation draws the same card.
struct ChatToolStep {
    enum State: Equatable { case running, done, failed, stopped }
    let id: String
    let name: String
    let state: State
    let input: [String: Any]
    let output: String
    let startedAt: Date?
    let duration: TimeInterval?

    /// `active` is false once the turn is over: a call that never reported back stopped.
    init(entry: ChatEntry, active: Bool = true) {
        id = entry.id
        var name = entry.text
        var suffixState: State?
        for (suffix, state) in [(" · done", State.done), (" · failed", State.failed)] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count)); suffixState = state
        }
        self.name = name
        // The detail holds the input as one line of JSON; older rows appended the result after it.
        let split = entry.detail.firstIndex(of: "\n")
        let head = split.map { String(entry.detail[..<$0]) } ?? entry.detail
        input = (head.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let saved = split.map { String(entry.detail[entry.detail.index(after: $0)...]) } ?? ""
        output = (entry.output.isEmpty ? saved : entry.output).trimmingCharacters(in: .whitespacesAndNewlines)
        startedAt = entry.startedAt
        if let failed = entry.failed { state = failed ? .failed : .done }
        else if let suffixState { state = suffixState }
        else { state = active ? .running : .stopped }
        if let start = entry.startedAt, let end = entry.finishedAt { duration = max(0, end.timeIntervalSince(start)) } else { duration = nil }
    }

    var isAgent: Bool { name == "Task" || name == "Agent" }
    var symbol: String { ChatToolActivity.symbol(for: name) }
    var action: String { ChatToolActivity.describe(name: name, input: input) }
    var target: String? { ChatToolActivity.target(name: name, input: input) }

    /// "done in 1.2s", "failed after 16s", "running", "stopped".
    var stateLine: String {
        switch state {
        case .running: return "Running"
        case .stopped: return "Stopped"
        case .done: return duration.map { "Done · " + Self.format($0) } ?? "Done"
        case .failed: return duration.map { "Failed · " + Self.format($0) } ?? "Failed"
        }
    }
    /// What VoiceOver says: the action, then how it went.
    var accessibilityLabel: String {
        let how: String
        switch state {
        case .running: how = "running"
        case .stopped: how = "stopped"
        case .done: how = duration.map { "done in " + Self.spoken($0) } ?? "done"
        case .failed: how = duration.map { "failed after " + Self.spoken($0) } ?? "failed"
        }
        return action + ", " + how
    }

    static func format(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        let whole = Int(seconds.rounded())
        return "\(whole / 60)m \(String(format: "%02d", whole % 60))s"
    }
    static func spoken(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1f seconds", seconds) }
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(whole) seconds" }
        return "\(whole / 60) minutes \(whole % 60) seconds"
    }

    // MARK: Output

    static let collapsedLines = 12
    static let collapsedCharacters = 1_500
    static let expandedCharacters = 20_000

    /// The output to draw and whether more is hidden. Collapsed shows the first lines, or the
    /// last ones for a failed step (where the error is); expanded still stops at a hard cap so
    /// a huge log cannot stall the transcript.
    static func capped(_ output: String, showAll: Bool, tail: Bool = false) -> (text: String, truncated: Bool) {
        if showAll {
            guard output.count > expandedCharacters else { return (output, false) }
            return (String(output.prefix(expandedCharacters)) + "\n…", true)
        }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let truncated = lines.count > collapsedLines || output.count > collapsedCharacters
        if tail {
            var text = lines.suffix(collapsedLines).joined(separator: "\n")
            if text.count > collapsedCharacters { text = String(text.suffix(collapsedCharacters)) }
            return (truncated ? "…\n" + text : text, truncated)
        }
        var text = lines.prefix(collapsedLines).joined(separator: "\n")
        if text.count > collapsedCharacters { text = String(text.prefix(collapsedCharacters)) }
        return (text, truncated)
    }
}

/// A helper agent started by a Task or Agent call: who it is and what it is doing now.
struct ChatToolAgent {
    let category: String
    let name: String
    let task: String
    let kind: String?
    let steps: [ChatToolStep]

    @MainActor
    init(call: ChatToolStep, children: [ChatEntry], active: Bool) {
        let description = (call.input["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let type = (call.input["subagent_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        kind = type?.isEmpty == false ? type : nil
        category = DroneRegistry.assignedCategory(id: "worker-" + call.id, title: description, type: kind,
                                                  description: description)
        name = DroneRegistry.speaker(for: category).name
        let stripped = DroneRegistry.strippingName(description)
        task = stripped.isEmpty ? (kind.map { "A " + $0 + " helper" } ?? "A helper agent") : stripped.prefix(1).uppercased() + stripped.dropFirst()
        let running = active && call.state == .running
        steps = children.map { ChatToolStep(entry: $0, active: running) }
    }

    /// The step the agent is on now: the newest running one, else the newest.
    var current: ChatToolStep? { steps.last { $0.state == .running } ?? steps.last }
    var finishedCount: Int { steps.filter { $0.state == .done || $0.state == .failed }.count }
}

// MARK: Views

/// A small spinning arc while a step runs. With Reduce Motion on it holds still.
struct ChatToolSpinner: View {
    var size: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let angle = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360
            Circle().trim(from: 0, to: 0.7)
                .stroke(DesignTokens.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(angle))
        }
        .accessibilityHidden(true)
    }
}

/// The trailing state: a spinner and elapsed time while running, then a tick or a cross and the duration.
struct ChatToolStateBadge: View {
    let step: ChatToolStep
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 5) {
            switch step.state {
            case .running:
                if reduceMotion {
                    Circle().fill(DesignTokens.working).frame(width: 6, height: 6)
                    Text("Running")
                } else {
                    ChatToolSpinner()
                    if let start = step.startedAt {
                        TimelineView(.periodic(from: start, by: 1)) { context in
                            Text(ChatToolStep.format(max(0, context.date.timeIntervalSince(start))).replacingOccurrences(of: ".0s", with: "s"))
                                .monospacedDigit()
                        }
                    }
                }
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(DesignTokens.done)
                if let duration = step.duration { Text(ChatToolStep.format(duration)).monospacedDigit() }
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(DesignTokens.danger)
                if let duration = step.duration { Text(ChatToolStep.format(duration)).monospacedDigit() }
            case .stopped:
                Image(systemName: "stop.circle").foregroundStyle(DesignTokens.textTertiary)
                Text("Stopped")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(step.state == .failed ? DesignTokens.danger : DesignTokens.textSecondary)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// The tool's icon in a soft tile; the tile takes the state's colour when the step ends badly.
struct ChatToolIcon: View {
    let step: ChatToolStep
    var body: some View {
        Image(systemName: step.symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(step.state == .failed ? DesignTokens.danger : step.state == .running ? DesignTokens.accentText : DesignTokens.textSecondary)
            .frame(width: 26, height: 26)
            .background(step.state == .running ? DesignTokens.accentTint : DesignTokens.fill,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The output of a step in a monospaced well: capped, with Show more for the rest.
struct ChatToolOutput: View {
    let output: String
    let failed: Bool
    @State private var showAll = false
    var body: some View {
        let shown = ChatToolStep.capped(output, showAll: showAll, tail: failed)
        VStack(alignment: .leading, spacing: 6) {
            Text(shown.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(DesignTokens.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if shown.truncated || showAll {
                EventButton(id: "ChatToolCard.showMore", surface: "chat") { showAll.toggle() } label: {
                    Text(showAll ? "Show less" : "Show more")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(DesignTokens.accentText)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                }
                .buttonStyle(ChatQuietButtonStyle(radius: DesignTokens.Radius.small))
                .accessibilityLabel(showAll ? "Show less output" : "Show all output")
            }
        }
        .padding(10)
        .background(DesignTokens.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous).strokeBorder(DesignTokens.border))
    }
}

/// One tool call as a card. The header opens the output; a helper agent's card shows its face,
/// name, task and the step it is on, and opens to the steps it has taken.
struct ChatToolCard: View {
    let entry: ChatEntry
    let children: [ChatEntry]
    let active: Bool
    @Binding var expanded: Set<String>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var step: ChatToolStep { ChatToolStep(entry: entry, active: active) }
    private var isOpen: Bool { expanded.contains(entry.id) }
    private func toggle() {
        withAnimation(DesignTokens.Motion.animation(reduceMotion: reduceMotion)) {
            if isOpen { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
        }
    }

    var body: some View {
        let step = step
        VStack(alignment: .leading, spacing: 8) {
            if step.isAgent {
                agentCard(step, ChatToolAgent(call: step, children: children, active: active))
            } else {
                toolCard(step)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(DesignTokens.cardSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous)
            .strokeBorder(step.state == .failed ? DesignTokens.danger.opacity(0.45) : DesignTokens.border))
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func toolCard(_ step: ChatToolStep) -> some View {
        let hasOutput = !step.output.isEmpty
        EventButton(id: "ChatToolCard.toggle", surface: "chat") { if hasOutput { toggle() } } label: {
            HStack(alignment: .center, spacing: 10) {
                ChatToolIcon(step: step)
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.action).font(.system(size: 12.5, weight: .medium)).foregroundStyle(DesignTokens.text).lineLimit(1)
                    if let target = step.target {
                        Text(target).font(.system(size: 11, design: .monospaced)).foregroundStyle(DesignTokens.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                ChatToolStateBadge(step: step)
                if hasOutput {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesignTokens.textTertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
            }
            .padding(2)
            .contentShape(Rectangle())
        }
        .buttonStyle(ChatQuietButtonStyle(radius: DesignTokens.Radius.medium))
        .accessibilityLabel(step.accessibilityLabel)
        .accessibilityHint(hasOutput ? (isOpen ? "Hides the output" : "Shows the output") : "")
        .accessibilityValue(isOpen ? "Output shown" : "")
        if isOpen && hasOutput {
            ChatToolOutput(output: step.output, failed: step.state == .failed).padding(.leading, 36)
        }
    }

    @ViewBuilder private func agentCard(_ step: ChatToolStep, _ agent: ChatToolAgent) -> some View {
        EventButton(id: "ChatToolCard.agentToggle", surface: "chat") { if !agent.steps.isEmpty || !step.output.isEmpty { toggle() } } label: {
            HStack(alignment: .top, spacing: 10) {
                ChatToolAgentFace(category: agent.category, running: step.state == .running)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(agent.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DesignTokens.text)
                        Text(agent.kind.map { "Helper agent · " + $0 } ?? "Helper agent")
                            .font(.system(size: 11)).foregroundStyle(DesignTokens.textTertiary).lineLimit(1)
                    }
                    Text(agent.task).font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    currentStep(step, agent).padding(.top, 2)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                ChatToolStateBadge(step: step)
                if !agent.steps.isEmpty || !step.output.isEmpty {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesignTokens.textTertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
            }
            .padding(2)
            .contentShape(Rectangle())
        }
        .buttonStyle(ChatQuietButtonStyle(radius: DesignTokens.Radius.medium))
        .accessibilityLabel(agentLabel(step, agent))
        .accessibilityHint(isOpen ? "Hides the agent's steps" : "Shows the agent's steps")
        if isOpen {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(agent.steps, id: \.id) { child in
                    HStack(spacing: 8) {
                        Image(systemName: child.symbol).font(.system(size: 10.5)).foregroundStyle(DesignTokens.textSecondary)
                            .frame(width: 16).accessibilityHidden(true)
                        Text(child.action).font(.system(size: 11.5)).foregroundStyle(DesignTokens.text).lineLimit(1)
                        Spacer(minLength: 6)
                        ChatToolStateBadge(step: child)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(child.accessibilityLabel)
                }
                if !step.output.isEmpty { ChatToolOutput(output: step.output, failed: step.state == .failed).padding(.top, 4) }
            }
            .padding(.leading, 46)
        }
    }

    @ViewBuilder private func currentStep(_ step: ChatToolStep, _ agent: ChatToolAgent) -> some View {
        HStack(spacing: 6) {
            if let current = agent.current, step.state == .running {
                Image(systemName: current.symbol).font(.system(size: 10.5)).foregroundStyle(DesignTokens.accentText)
                Text(current.action).font(.system(size: 11.5, weight: .medium)).foregroundStyle(DesignTokens.text).lineLimit(1)
                if current.state == .running { ChatToolSpinner(size: 10) }
            } else if step.state == .running {
                Text("Getting started").font(.system(size: 11.5)).foregroundStyle(DesignTokens.textSecondary)
            } else {
                Text(agent.steps.isEmpty ? step.stateLine : "\(agent.finishedCount) of \(agent.steps.count) steps finished")
                    .font(.system(size: 11.5)).foregroundStyle(DesignTokens.textSecondary)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(DesignTokens.fill, in: Capsule())
        .accessibilityHidden(true)
    }

    private func agentLabel(_ step: ChatToolStep, _ agent: ChatToolAgent) -> String {
        var parts = ["Helper agent " + agent.name, agent.task, step.accessibilityLabel.components(separatedBy: ", ").last ?? ""]
        if step.state == .running, let current = agent.current { parts.append("now: " + current.action) }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The helper agent's portrait from the cast, or its symbol when personas are off.
struct ChatToolAgentFace: View {
    let category: String
    let running: Bool
    var body: some View {
        let drone = DroneRegistry.speaker(for: category)
        let image = AgentPresentation.shared.personasEnabled ? SharedFaceImageCache.shared.image(named: drone.portraitAsset) : nil
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                Image(systemName: drone.symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(DesignTokens.text)
            }
        }
        .frame(width: 34, height: 34)
        .background(DesignTokens.fill)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(running ? drone.color : DesignTokens.border, lineWidth: running ? 2 : 1))
        .accessibilityHidden(true)
    }
}
