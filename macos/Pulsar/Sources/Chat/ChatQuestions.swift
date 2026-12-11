import SwiftUI

/// One AskUserQuestion call: Claude asks one to four questions, each with two to four
/// options, and waits. The CLI's tool schema (Claude Code 2.1.334) takes the answers back in
/// `updatedInput.answers`, keyed by the question text, multi-select labels joined by ", ".
struct ChatQuestionSet: Equatable {
    struct Option: Equatable { var label: String; var detail: String }
    struct Question: Equatable, Identifiable {
        var question: String
        var header: String
        var options: [Option]
        var multiSelect: Bool
        var id: String { question }
    }
    /// How an answer reaches the CLI.
    enum Route: Equatable {
        /// Seen in the stream; no answer channel known yet.
        case pending
        /// `--permission-prompt-tool stdio`: a control_request the chat answers itself.
        case control(requestID: String)
    }
    static let tool = "AskUserQuestion"

    var toolUseID: String?
    var input: [String: AnyHashable]
    var questions: [Question]
    var route: Route = .pending

    init?(input raw: Any?, toolUseID: String? = nil) {
        guard let input = raw as? [String: Any], let list = input["questions"] as? [[String: Any]] else { return nil }
        let questions = list.compactMap { item -> Question? in
            guard let text = item["question"] as? String, !text.isEmpty else { return nil }
            let options = (item["options"] as? [[String: Any]] ?? []).compactMap { option -> Option? in
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                return Option(label: label, detail: option["description"] as? String ?? "")
            }
            return Question(question: text, header: item["header"] as? String ?? "", options: options,
                            multiSelect: item["multiSelect"] as? Bool ?? false)
        }
        guard !questions.isEmpty, let hashable = Self.hashable(input) as? [String: AnyHashable] else { return nil }
        self.toolUseID = toolUseID; self.input = hashable; self.questions = questions
    }

    /// The tool input with the answers added: what the CLI expects back in `updatedInput`.
    func updatedInput(_ answers: [String: String]) -> [String: Any] {
        var result: [String: Any] = input
        result["answers"] = answers
        return result
    }

    /// The answer for one question: the chosen labels, or typed text when there is any.
    static func answer(selected: [String], typed: String) -> String {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? selected.joined(separator: ", ") : text
    }

    /// The answers as a message, for a route that can only take a new user turn.
    func summary(_ answers: [String: String]) -> String {
        questions.compactMap { question in
            answers[question.question].map { question.question + "\n" + $0 }
        }.joined(separator: "\n\n")
    }

    private static func hashable(_ value: Any) -> AnyHashable? {
        switch value {
        case let dictionary as [String: Any]:
            var result: [String: AnyHashable] = [:]
            for (key, item) in dictionary { guard let item = hashable(item) else { return nil }; result[key] = item }
            return result
        case let array as [Any]:
            var result: [AnyHashable] = []
            for item in array { guard let item = hashable(item) else { return nil }; result.append(item) }
            return result
        case let number as NSNumber: return number
        case let string as String: return string
        case is NSNull: return NSNull()
        default: return nil
        }
    }
}

/// The question card above the composer: each question with its options as choices, a
/// free-text answer, and Send. Single-select questions take one choice; multi-select take any.
struct ChatQuestionCard: View {
    @ObservedObject var model: NativeChatModel
    let set: ChatQuestionSet
    @State private var selected: [String: [String]] = [:]
    @State private var typed: [String: String] = [:]

    private var answers: [String: String] {
        var result: [String: String] = [:]
        for question in set.questions {
            let answer = ChatQuestionSet.answer(selected: selected[question.question] ?? [], typed: typed[question.question] ?? "")
            if !answer.isEmpty { result[question.question] = answer }
        }
        return result
    }
    private var complete: Bool { answers.count == set.questions.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble").foregroundStyle(DesignTokens.accent).accessibilityHidden(true)
                Text(set.questions.count == 1 ? "Claude is asking" : "Claude is asking \(set.questions.count) questions")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 8)
            }
            ForEach(set.questions) { question in questionView(question) }
            if model.questionAnswerable {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    EventButton(id: "ChatQuestionCard.send", surface: "chat", "Send answer") { model.answerQuestion(answers) }
                        .buttonStyle(.borderedProminent).disabled(!complete)
                        .help(complete ? "Sends your answer to Claude" : "Answer every question first")
                }
            } else {
                Text(model.questionHint).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
            }
        }
        .padding(12)
        .background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12).padding(.top, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Claude’s question")
    }

    @ViewBuilder private func questionView(_ question: ChatQuestionSet.Question) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !question.header.isEmpty {
                Text(question.header.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
            }
            Text(question.question).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            ForEach(question.options, id: \.label) { option in
                let on = selected[question.question]?.contains(option.label) == true
                EventButton(id: "ChatQuestionCard.option", surface: "chat", action: { toggle(option.label, in: question) }) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: question.multiSelect ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(on ? DesignTokens.accent : DesignTokens.textSecondary).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).font(.system(size: 12, weight: .medium))
                            if !option.detail.isEmpty {
                                Text(option.detail).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(on ? DesignTokens.accent.opacity(0.12) : DesignTokens.surface, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.questionAnswerable)
                .accessibilityLabel(option.label + (option.detail.isEmpty ? "" : ", " + option.detail))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            TextField("Or type your own answer", text: Binding(get: { typed[question.question] ?? "" },
                                                                 set: { typed[question.question] = $0 }))
                .textFieldStyle(.roundedBorder).font(.system(size: 12))
                .disabled(!model.questionAnswerable)
                .accessibilityLabel("Your own answer to: " + question.question)
        }
    }

    private func toggle(_ label: String, in question: ChatQuestionSet.Question) {
        var list = selected[question.question] ?? []
        if question.multiSelect {
            if let index = list.firstIndex(of: label) { list.remove(at: index) } else { list.append(label) }
        } else { list = list == [label] ? [] : [label] }
        selected[question.question] = list
    }
}
