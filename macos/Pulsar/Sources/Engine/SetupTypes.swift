import Foundation

/// The independently selectable parts of "Install Pulsar into Claude".
enum SetupGroup: String, CaseIterable, Codable, Sendable, Hashable {
    /// Stop / UserPromptSubmit hooks: Pulsar speaks when a turn ends.
    case voice
    /// SubagentStart / SubagentStop hooks: sub-agents appear as named drones.
    case drones
    /// SessionStart hook: the voice directive and the Pulsar persona, injected
    /// into every session. Changes how Claude talks, so it is opt-in.
    case persona
    /// Pulsar's status line (added only when absent).
    case statusLine
    /// The "Pulsar: Chief of Staff" plugin for Claude.
    case commandCentre
    /// The one-time workspace starter skill.
    case workspace

    var title: String {
        switch self {
        case .voice: return "Voice"
        case .drones: return "Drone agents"
        case .persona: return "Session voice instructions"
        case .statusLine: return "Status line"
        case .commandCentre: return "Pulsar: Chief of Staff"
        case .workspace: return "Workspace starter"
        }
    }

    var detail: String {
        switch self {
        case .voice: return "Hooks that speak a short line in Kokoro when a turn ends."
        case .drones: return "Hooks that show each sub-agent as a named Pulsar drone with its own voice."
        case .persona: return "A session-start note that follows Agent names and personas in Settings. Turn personas off for plain role titles and factual speech."
        case .statusLine: return "Orbit's status line, with a usage recorder for System health. If you already have a status line, it still shows exactly as before: Orbit only reads the usage numbers in front of it. Undo in Settings puts your original setting back."
        case .commandCentre: return "The Claude plugin that adds the Chief of Staff pane, /cos and the status line view."
        case .workspace: return "A one-time skill your Chief of Staff runs to create your sections and sessions."
        }
    }
}

enum StatusLineMode: String, Codable, Sendable { case skip, add, chain }

struct SetupOptions: Sendable {
    var groups: Set<SetupGroup>
    var statusLine: StatusLineMode

    /// What the original "Set up Claude Code" button always installed.
    static let everything = SetupOptions(groups: [.voice, .drones, .persona], statusLine: .add)
    /// Onboarding default: voice and drones on, persona off, status line only
    /// when there isn't one already.
    static let recommended = SetupOptions(groups: [.voice, .drones, .persona], statusLine: .add)
}

struct SetupChange: Identifiable, Sendable {
    let id = UUID()
    let group: SetupGroup
    let text: String
    let isChange: Bool
}

/// What Pulsar changed in `~/.claude`, so uninstall can put back exactly what
/// was there. Kept at `~/.pulsar/claude-setup.json`, beside the Claude dir's
/// parent (the home folder in normal use, a temp folder in tests).
struct SetupManifest: Codable {
    var installedAt = Date()
    var groups: [String] = []
    var backups: [String] = []
    var commandCentrePlugin = false
    var workspaceSkill = false
    /// settings.json didn't exist before Pulsar; uninstall removes it if empty.
    var createdSettings = false
    /// ~/.claude/skills didn't exist before Pulsar; uninstall removes it if empty.
    var createdSkillsDir = false
    /// The user's own statusLine object, kept while Pulsar's chain wraps it.
    var previousStatusLineJSON: Data?

    var previousStatusLine: [String: Any]? {
        get { previousStatusLineJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        set { previousStatusLineJSON = newValue.flatMap { try? JSONSerialization.data(withJSONObject: $0) } }
    }

    static func url(claudeDir: URL) -> URL {
        claudeDir.deletingLastPathComponent().appendingPathComponent(".pulsar/claude-setup.json")
    }

    static func load(claudeDir: URL) -> SetupManifest? {
        guard let d = try? Data(contentsOf: url(claudeDir: claudeDir)) else { return nil }
        return try? JSONDecoder().decode(SetupManifest.self, from: d)
    }

    func save(claudeDir: URL) {
        let u = Self.url(claudeDir: claudeDir)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: u, options: .atomic) }
    }

    static func remove(claudeDir: URL) {
        try? FileManager.default.removeItem(at: url(claudeDir: claudeDir))
    }
}
