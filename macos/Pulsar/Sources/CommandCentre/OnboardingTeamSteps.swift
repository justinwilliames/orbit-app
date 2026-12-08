import AppKit
import SwiftUI

// Part two of first-run setup: the out-of-the-box drones. Six steps after the nine
// in OnboardingView, each one skippable: meet the team, pick drones, About you,
// brief up to three drones, connect tools and a first task. Version 1 ships Iris,
// Echo and Vector, with Pulsar always on to route the work (Justin, 8 Dec 2026).
//
// Data: questions.json and first-tasks.json in claude-integration/context, read
// from the app's bundled resources. Context: DroneContextStore (about-you.md and
// each drone's brain). Nothing here sends anything; the first-task buttons only
// draft a message to the Orchestrator through the Missions draft path.

enum TeamStep: Int, CaseIterable, Identifiable {
    case meet, pick, aboutYou, brief, connect, firstTask
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .meet: return "Meet the team"
        case .pick: return "Pick your drones"
        case .aboutYou: return "About you"
        case .brief: return "Brief your drones"
        case .connect: return "Connect tools"
        case .firstTask: return "First task"
        }
    }

    var detail: String {
        switch self {
        case .meet: return "These are the drones. Each one has a job. Pulsar routes the work between them."
        case .pick: return "Choose who works for you. More drones are coming later."
        case .aboutYou: return "Tell the drones about you once. Every drone reads this before it works."
        case .brief: return "Answer a few questions for up to three drones. The others ask when they first work for you."
        case .connect: return "Only the tools your drones use are listed. You can add keys now or later."
        case .firstTask: return "Give each drone a first job. Every first task only reads."
        }
    }
}

/// The rules and copy of part two, kept apart from the view so tests can check them.
enum TeamSetup {
    /// Drones ready in version 1: each has a pack in toolkits.json.
    static let readyDrones: Set<String> = ["pulsar", "iris", "echo", "vector"]
    /// Pulsar routes the work, so it is always on and never in the pick list.
    static let alwaysOn = "pulsar"
    static let defaultPicks = ["iris", "echo", "vector"]
    static let maxBriefed = 3

    static let picksKey = "onboarding.pickedDrones"
    static let stepKey = "onboarding.teamStep"
    static let skippedKey = "onboarding.teamSkipped"

    /// One line per drone, in plain words.
    static let promises: [String: String] = [
        "pulsar": "Routes your work to the right drone and keeps you posted.",
        "iris": "Plans and checks your lifecycle programs across email, texts and push.",
        "echo": "Writes and sharpens your copy, docs and launch notes.",
        "vector": "Turns plans into clear specs and keeps scope in check.",
        "voyager": "Finds the numbers and explains what they mean.",
        "sentinel": "Reviews work for mistakes and security risks.",
        "nova": "Builds and fixes software.",
        "nebula": "Designs screens, images and the small details.",
        "atlas": "Keeps your apps and systems running.",
        "meridian": "Flags legal and compliance risks.",
    ]

    static let comingLater = "Coming later"
    static let alwaysOnLabel = "Always on"
    static let noKeysNeeded = "No keys needed for these drones."
    static let keysIntro = "Your drones can use these tools. Add keys only for the ones you use."
    static let keysWhere = "Keys go in Settings, under Models, in the Connectors list. They stay in your Mac's Keychain."
    static let openSettings = "Open Settings"
    static let briefCaption = "You wrote these answers, so they go straight into each drone's brain when you save. Drones you do not brief here ask on first use."
    static let firstTaskCaption = "Each button writes a message to the Orchestrator for you to check and send. Nothing is sent for you."
    static let aboutYouSaved = "Saved. Every drone reads this before it works."
    static let fieldLabels: [String] = ["Your role", "Your business", "Your audience", "Tools you use", "Tone", "Things never to do"]

    /// Every user-visible string part two can show, for the plain-language test.
    static func allCopy(data: TeamSetupData) -> [String] {
        TeamStep.allCases.flatMap { [$0.title, $0.detail] } + Array(promises.values)
            + [comingLater, alwaysOnLabel, noKeysNeeded, keysIntro, keysWhere, openSettings, briefCaption,
               firstTaskCaption, aboutYouSaved, "Skip", "Skipped", "Done", "Optional", "Save", "Save answers", "Continue", "Back"]
            + fieldLabels + data.questions.values.flatMap { $0 }
            + data.firstTasks.keys.map { firstTaskDraft(drone: $0, task: data.firstTasks[$0] ?? "") }
    }

    /// Ready drones first (Pulsar, then the picks), then the rest by name.
    static func order(_ drones: [String]) -> [String] {
        let ready = ["pulsar", "iris", "echo", "vector"].filter(drones.contains)
        return ready + drones.filter { !readyDrones.contains($0) }.sorted()
    }

    static func isPickable(_ drone: String) -> Bool { readyDrones.contains(drone) && drone != alwaysOn }

    /// Picks as stored, or the defaults when nothing was saved. Unknown or unready names are dropped.
    static func picks(from defaults: UserDefaults) -> [String] {
        guard let stored = defaults.array(forKey: picksKey) as? [String] else { return defaultPicks }
        return order(stored.filter(isPickable))
    }

    /// The drones that will work: Pulsar plus the picks.
    static func active(picks: [String]) -> [String] {
        [alwaysOn] + order(picks.filter(isPickable))
    }

    /// Up to three drones to brief now: the picks that have questions, then Pulsar.
    static func briefable(picks: [String], questions: [String: [String]]) -> [String] {
        let picked = order(picks.filter(isPickable)).filter { !(questions[$0] ?? []).isEmpty }
        let withPulsar = (questions[alwaysOn] ?? []).isEmpty ? picked : picked + [alwaysOn]
        return Array(withPulsar.prefix(maxBriefed))
    }

    /// The connectors the active drones' toolkits use, each once, in catalog order.
    static func connectors(for drones: [String], catalog: ToolkitCatalog?) -> [Connector] {
        guard let catalog else { return [] }
        let wanted = Set(catalog.toolkits.filter { drones.contains($0.drone) }.flatMap(\.connectors))
        return catalog.connectors.filter { wanted.contains($0.id) }
    }

    /// The brain entry for one drone's answers, or nil when every answer is blank.
    static func briefingText(questions: [String], answers: [String]) -> String? {
        let pairs = zip(questions, answers).compactMap { question, answer -> String? in
            let clean = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : "Q: \(question)\nA: \(clean)"
        }
        guard !pairs.isEmpty else { return nil }
        return "Answers from setup, written by the user.\n\n" + pairs.joined(separator: "\n\n")
    }

    /// Proposes the answers and approves them at once: the user wrote them, so the
    /// approval is theirs. Returns nil when there was nothing to save.
    @discardableResult
    static func brief(store: DroneContextStore, drone: String, questions: [String], answers: [String]) throws -> BrainProposal? {
        guard let text = briefingText(questions: questions, answers: answers) else { return nil }
        let proposal = try store.propose(drone: drone, text: text)
        try store.approve(id: proposal.id, drone: drone)
        return proposal
    }

    static func personaName(_ drone: String) -> String {
        DroneRegistry.drone(for: drone)?.personaName ?? drone.capitalized
    }

    /// The Orchestrator draft for a first task. It names the drone and keeps the read-only line.
    static func firstTaskDraft(drone: String, task: String) -> String {
        let role = DroneRegistry.drone(for: drone)?.role ?? "drone"
        return "First task for \(personaName(drone)), our \(role) drone: \(task)"
    }

    static func defaultStore() -> DroneContextStore {
        let home = UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser
        return DroneContextStore(root: DroneContextStore.defaultRoot(home: home), knownDrones: Set(DroneRegistry.categories))
    }
}

/// questions.json and first-tasks.json, as the app ships them.
struct TeamSetupData: Equatable {
    var questions: [String: [String]] = [:]
    var firstTasks: [String: String] = [:]
    var readOnlyLine = ""

    private struct QuestionsFile: Decodable { let drones: [String: [String]] }
    private struct TasksFile: Decodable { let readOnlyLine: String; let tasks: [String: String] }

    /// Reads both files from a context folder. A missing or broken file reads as empty.
    static func load(from folder: URL) -> TeamSetupData {
        var data = TeamSetupData()
        let decoder = JSONDecoder()
        if let raw = try? Data(contentsOf: folder.appendingPathComponent("questions.json")),
           let file = try? decoder.decode(QuestionsFile.self, from: raw) { data.questions = file.drones }
        if let raw = try? Data(contentsOf: folder.appendingPathComponent("first-tasks.json")),
           let file = try? decoder.decode(TasksFile.self, from: raw) {
            data.firstTasks = file.tasks
            data.readOnlyLine = file.readOnlyLine
        }
        return data
    }

    /// claude-integration/context inside the app's bundled resources.
    static var bundledFolder: URL? {
        let fromRoot = PulsarResources.root.appendingPathComponent("claude-integration/context", isDirectory: true)
        if FileManager.default.fileExists(atPath: fromRoot.appendingPathComponent("first-tasks.json").path) { return fromRoot }
        return ToolkitCatalog.bundledFolder?.deletingLastPathComponent().appendingPathComponent("context", isDirectory: true)
    }

    static func bundled() -> TeamSetupData { bundledFolder.map(load(from:)) ?? TeamSetupData() }
}

@MainActor
final class OnboardingTeamModel: ObservableObject {
    /// The part-two step on screen, or nil while part one shows.
    @Published var step: TeamStep? {
        didSet {
            if let step { defaults.set(step.rawValue, forKey: TeamSetup.stepKey) } else { defaults.removeObject(forKey: TeamSetup.stepKey) }
        }
    }
    @Published private(set) var picks: [String]
    @Published private(set) var skipped: Set<TeamStep>
    @Published var about: AboutYou
    @Published var answers: [String: [String]] = [:]
    @Published private(set) var aboutSaved: Bool
    @Published private(set) var briefed: Set<String> = []
    @Published private(set) var drafted: Set<String> = []
    @Published var notes: [TeamStep: String] = [:]

    let store: DroneContextStore
    let data: TeamSetupData
    let catalog: ToolkitCatalog?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = UISnapshotMode.defaults, store: DroneContextStore = TeamSetup.defaultStore(),
         data: TeamSetupData = .bundled(), catalog: ToolkitCatalog? = ToolkitCatalog.bundled()) {
        self.defaults = defaults
        self.store = store
        self.data = data
        self.catalog = catalog
        step = (defaults.object(forKey: TeamSetup.stepKey) as? Int).flatMap(TeamStep.init(rawValue:))
        picks = TeamSetup.picks(from: defaults)
        skipped = Set((defaults.array(forKey: TeamSetup.skippedKey) as? [Int] ?? []).compactMap(TeamStep.init(rawValue:)))
        let saved = store.readAboutYou()
        about = saved
        aboutSaved = !saved.isEmpty
    }

    var active: [String] { TeamSetup.active(picks: picks) }
    var briefable: [String] { TeamSetup.briefable(picks: picks, questions: data.questions) }
    var connectors: [Connector] { TeamSetup.connectors(for: active, catalog: catalog) }

    func isPicked(_ drone: String) -> Bool { drone == TeamSetup.alwaysOn || picks.contains(drone) }

    func toggle(_ drone: String) {
        guard TeamSetup.isPickable(drone) else { return }
        picks = picks.contains(drone) ? picks.filter { $0 != drone } : TeamSetup.order(picks + [drone])
        defaults.set(picks, forKey: TeamSetup.picksKey)
    }

    // MARK: Navigation

    func start() { step = .meet }
    func next() {
        guard let step else { return }
        self.step = TeamStep(rawValue: step.rawValue + 1) ?? .firstTask
    }
    /// Back from the first part-two step returns to part one's last step.
    func back() {
        guard let step else { return }
        self.step = TeamStep(rawValue: step.rawValue - 1)
    }
    func skip(_ step: TeamStep) {
        skipped.insert(step)
        defaults.set(skipped.map(\.rawValue).sorted(), forKey: TeamSetup.skippedKey)
        if step != .firstTask { next() }
    }
    /// Setup finished: part two leaves no step behind.
    func finished() { step = nil }

    func done(_ step: TeamStep) -> Bool {
        switch step {
        case .meet: return false
        case .pick: return defaults.object(forKey: TeamSetup.picksKey) != nil
        case .aboutYou: return aboutSaved
        case .brief: return !briefed.isEmpty
        case .connect: return false
        case .firstTask: return !drafted.isEmpty
        }
    }

    // MARK: Saving

    func saveAbout() {
        do {
            try store.writeAboutYou(about)
            aboutSaved = true
            notes[.aboutYou] = TeamSetup.aboutYouSaved
        } catch {
            notes[.aboutYou] = "Could not save: \(error.localizedDescription)"
        }
    }

    func answer(_ drone: String, _ index: Int) -> String {
        let list = answers[drone] ?? []
        return index < list.count ? list[index] : ""
    }

    func setAnswer(_ drone: String, _ index: Int, _ value: String) {
        var list = answers[drone] ?? Array(repeating: "", count: (data.questions[drone] ?? []).count)
        while list.count <= index { list.append("") }
        list[index] = value
        answers[drone] = list
    }

    /// One proposal per drone with answers, approved at once. A drone already briefed
    /// in this run is not written twice.
    func saveBriefing() {
        var saved: [String] = []
        for drone in briefable where !briefed.contains(drone) {
            do {
                if try TeamSetup.brief(store: store, drone: drone, questions: data.questions[drone] ?? [],
                                       answers: answers[drone] ?? []) != nil {
                    briefed.insert(drone)
                    saved.append(TeamSetup.personaName(drone))
                }
            } catch DroneContextError.textTooLong {
                notes[.brief] = "\(TeamSetup.personaName(drone))'s answers are too long. Shorten them and save again."
                return
            } catch {
                notes[.brief] = "Could not save \(TeamSetup.personaName(drone))'s answers: \(error.localizedDescription)"
                return
            }
        }
        notes[.brief] = saved.isEmpty ? "Nothing new to save. Write an answer first." : "Saved for " + saved.joined(separator: ", ") + "."
    }

    // MARK: First task

    func firstTaskDraft(_ drone: String) -> String? {
        data.firstTasks[drone].map { TeamSetup.firstTaskDraft(drone: drone, task: $0) }
    }

    /// Drafts the first task in the Orchestrator's composer through the Missions path. Never sends.
    func draftFirstTask(_ drone: String) {
        guard let text = firstTaskDraft(drone) else { return }
        MissionLinks.drafter(text, "First task for " + TeamSetup.personaName(drone))
        drafted.insert(drone)
    }
}

// MARK: - View

struct OnboardingTeamStepsView: View {
    @ObservedObject var team: OnboardingTeamModel
    let openPulsarTeam: () -> Void
    /// Part one's required steps are done, so setup can finish.
    let canFinish: Bool
    /// Shown under the finish button while part one still needs something.
    let requiredLine: String
    let finish: () -> Void
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if let step = team.step {
            card(step)
            HStack {
                EventButton(id: "OnboardingTeam.back", surface: "setup", "Back") { team.back() }
                Spacer()
                if step == .firstTask {
                    EventButton(id: "OnboardingTeam.open_live_work", surface: "setup", "Open live work") {
                        guard canFinish else { return }
                        finish()
                    }.buttonStyle(PrimaryButtonStyle()).disabled(!canFinish)
                } else {
                    EventButton(id: "OnboardingTeam.continue", surface: "setup", "Continue") { team.next() }
                        .buttonStyle(PrimaryButtonStyle())
                }
            }
            if step == .firstTask && !canFinish {
                Text(requiredLine).font(.caption).foregroundStyle(DesignTokens.textSecondary)
            }
        }
    }

    private func card(_ step: TeamStep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(OnboardingStep.allCases.count + step.rawValue + 1). \(step.title)")
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                Spacer()
                Text(team.done(step) ? "Done" : team.skipped.contains(step) ? "Skipped" : "Optional")
                    .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            Text(step.detail).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            content(step)
            if let note = team.notes[step] {
                Text(note).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            EventButton(id: "OnboardingTeam.skip", surface: "setup", "Skip") { team.skip(step) }.buttonStyle(GhostButtonStyle())
        }
        .padding(DesignTokens.Space.md)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous).strokeBorder(DesignTokens.border))
    }

    @ViewBuilder private func content(_ step: TeamStep) -> some View {
        switch step {
        case .meet:
            ForEach(TeamSetup.order(DroneRegistry.categories), id: \.self) { drone in
                droneRow(drone) { EmptyView() }
            }
        case .pick:
            ForEach(TeamSetup.order(DroneRegistry.categories), id: \.self) { drone in
                droneRow(drone) {
                    if drone == TeamSetup.alwaysOn {
                        Text(TeamSetup.alwaysOnLabel).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    } else if TeamSetup.isPickable(drone) {
                        Toggle("", isOn: Binding(get: { team.isPicked(drone) }, set: { _ in team.toggle(drone) }))
                            .toggleStyle(.checkbox).labelsHidden()
                            .accessibilityLabel("Pick " + TeamSetup.personaName(drone))
                    } else {
                        Text(TeamSetup.comingLater).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    }
                }
            }
        case .aboutYou:
            ForEach(Array(AboutYou.sections.enumerated()), id: \.offset) { index, section in
                VStack(alignment: .leading, spacing: 4) {
                    Text(TeamSetup.fieldLabels[index]).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    TextField(TeamSetup.fieldLabels[index], text: Binding(
                        get: { team.about[keyPath: section.keyPath] },
                        set: { team.about[keyPath: section.keyPath] = $0 }), axis: .vertical)
                        .lineLimit(1...4).textFieldStyle(.roundedBorder).labelsHidden()
                }
            }
            EventButton(id: "OnboardingTeam.save_about_you", surface: "setup", "Save") { team.saveAbout() }
        case .brief:
            ForEach(team.briefable, id: \.self) { drone in
                VStack(alignment: .leading, spacing: 6) {
                    Text(TeamSetup.personaName(drone)).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    ForEach(Array((team.data.questions[drone] ?? []).enumerated()), id: \.offset) { index, question in
                        Text(question).font(.system(size: DesignTokens.TypeSize.caption))
                            .fixedSize(horizontal: false, vertical: true)
                        TextField("Your answer", text: Binding(get: { team.answer(drone, index) },
                                                              set: { team.setAnswer(drone, index, $0) }), axis: .vertical)
                            .lineLimit(1...3).textFieldStyle(.roundedBorder).labelsHidden()
                            .disabled(team.briefed.contains(drone))
                    }
                }
            }
            Text(TeamSetup.briefCaption).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            EventButton(id: "OnboardingTeam.save_answers", surface: "setup", "Save answers") { team.saveBriefing() }
        case .connect:
            let connectors = team.connectors
            if connectors.isEmpty {
                Text(TeamSetup.noKeysNeeded).font(.system(size: DesignTokens.TypeSize.caption))
            } else {
                Text(TeamSetup.keysIntro).font(.system(size: DesignTokens.TypeSize.caption))
                Text(connectors.map(\.name).joined(separator: ", ")).font(.system(size: DesignTokens.TypeSize.caption))
                    .fixedSize(horizontal: false, vertical: true)
                Text(TeamSetup.keysWhere).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                EventButton(id: "OnboardingTeam.open_settings", surface: "setup", TeamSetup.openSettings) {
                    if !SettingsWindowAction.shared.open(section: .providers) { openSettings() }
                }
            }
        case .firstTask:
            ForEach(team.active.filter { team.firstTaskDraft($0) != nil }, id: \.self) { drone in
                droneRow(drone) {
                    EventButton(id: "OnboardingTeam.first_task_" + drone, surface: "setup", "Draft") {
                        team.draftFirstTask(drone)
                        openPulsarTeam()
                    }
                }
            }
            Text(TeamSetup.firstTaskCaption).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func droneRow<Trailing: View>(_ drone: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        let cast = DroneRegistry.drone(for: drone)
        return HStack(alignment: .center, spacing: 10) {
            portrait(drone)
            VStack(alignment: .leading, spacing: 2) {
                Text(TeamSetup.personaName(drone) + (cast.map { " · " + $0.role } ?? ""))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                Text(TeamSetup.promises[drone] ?? "").font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing()
        }
    }

    @ViewBuilder private func portrait(_ drone: String) -> some View {
        let cast = DroneRegistry.drone(for: drone)
        if let cast, let image = SharedFaceImageCache.shared.image(named: cast.portraitAsset) {
            Image(nsImage: image).resizable().scaledToFill().frame(width: 32, height: 32).clipShape(AvatarShape())
                .accessibilityHidden(true)
        } else {
            Image(systemName: cast?.symbol ?? "circle.dashed").frame(width: 32, height: 32)
                .background(DesignTokens.surface, in: AvatarShape()).accessibilityHidden(true)
        }
    }
}
