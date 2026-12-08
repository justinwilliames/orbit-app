import Combine
import Darwin
import Foundation

struct HomeItem: Sendable {
    enum Route: Sendable {
        case new(brief: String)
        case existing(sessionId: String, message: String)
    }

    let id: String
    let title: String
    let why: String
    let source: String?
    let date: String?
    let evidence: [SessionSource]
    let outcome: String?
    let size: String?
    let route: Route

    var context: String {
        var lines = ["[home-item \(id)] \(title)"]
        switch route {
        case .new(let brief):
            lines += ["Route: new", "Brief: \(brief)"]
        case .existing(let sessionId, let message):
            lines += ["Route: existing", "Session: \(sessionId)", "Message: \(message)"]
        }
        lines.append("Evidence session ids: \(evidence.map(\.id).joined(separator: ", "))")
        return lines.joined(separator: "\n")
    }
}

enum HomeRowContent: Sendable {
    case item(HomeItem)
    case unreadable(String, String)
}

struct HomeRow: Identifiable, Sendable {
    let id: Int
    let content: HomeRowContent
}

struct HomeAction: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case skip, start }
    let action: Kind
    let at: String
}

struct HomeStatus: Decodable, Sendable {
    enum State: String, Decodable, Sendable { case started, done }
    let state: State
    let sessionId: String
    let updatedAt: String
}

private struct HomeSnapshot: Sendable {
    var rows: [HomeRow] = []
    var actions: [String: HomeAction] = [:]
    var statuses: [String: HomeStatus] = [:]
    var errors: [String] = []
}

@MainActor
final class HomeStore: ObservableObject {
    @Published private(set) var loading = true
    @Published private(set) var rows: [HomeRow] = []
    @Published private(set) var actions: [String: HomeAction] = [:]
    @Published private(set) var statuses: [String: HomeStatus] = [:]
    @Published private(set) var errors: [String] = []
    @Published private(set) var actionError: String?
    @Published private(set) var workingItemID: String?

    private let files: HomeFiles
    private var monitor: HomeDirectoryMonitor?
    private var revision = 0

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        files = HomeFiles(home: home)
        guard UserDefaults.standard.bool(forKey: "feature.home") else { return }
        monitor = HomeDirectoryMonitor(home: home) { [weak self] in
            Task { @MainActor [weak self] in self?.reload() }
        }
    }

    func reload() {
        guard UserDefaults.standard.bool(forKey: "feature.home") else { monitor = nil; return }
        loading = true
        revision += 1
        let requestedRevision = revision
        Task {
            let snapshot = await files.read()
            guard revision == requestedRevision else { return }
            rows = snapshot.rows
            actions = snapshot.actions
            statuses = snapshot.statuses
            errors = snapshot.errors
            loading = false
        }
    }

    func isSkipped(_ row: HomeRow) -> Bool {
        guard case .item(let item) = row.content else { return false }
        return actions[item.id]?.action == .skip && statuses[item.id] == nil
    }

    func skip(_ item: HomeItem) { perform(.skip, item: item) }
    /// Finished rows leave the list.
    var openRows: [HomeRow] {
        rows.filter { row in
            guard case .item(let item) = row.content else { return true }
            return statuses[item.id]?.state != .done
        }
    }

    func start(_ item: HomeItem) { perform(.start, item: item) }

    private func perform(_ action: HomeAction.Kind, item: HomeItem) {
        guard UserDefaults.standard.bool(forKey: "feature.home"), workingItemID == nil, statuses[item.id] == nil else { return }
        workingItemID = item.id
        actionError = nil
        Task {
            defer { workingItemID = nil }
            do {
                var teamRef: String?
                if action == .start {
                    let id = try await files.teamSessionID()
                    let ref = SessionSource(id: id, title: nil, section: nil).openRef
                    guard SessionLink.canOpen(ref) else { throw HomeFileError("Pulsar Team session id is invalid.") }
                    teamRef = ref
                }
                try await files.write(action, for: item.id)
                actions[item.id] = HomeAction(action: action, at: ISO8601DateFormatter().string(from: Date()))
                if let teamRef {
                    SessionLink.chat(SessionContext(id: teamRef, title: item.title, ask: item.context, section: "Home"))
                }
                reload()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

private struct HomeFileError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private actor HomeFiles {
    let home: URL
    let directory: URL

    init(home: URL) {
        self.home = home
        directory = home.appendingPathComponent(".claude/command-centre", isDirectory: true)
    }

    func teamSessionID() throws -> String {
        guard let raw = try json(home.appendingPathComponent(".claude/command-centre.json")) as? [String: Any],
              let id = raw["chiefOfStaffSessionId"] as? String, !id.isEmpty else {
            throw HomeFileError("Pulsar Team is not configured. Set chiefOfStaffSessionId in command-centre.json.")
        }
        return id
    }

    func read() -> HomeSnapshot {
        var snapshot = HomeSnapshot()
        do {
            if let root = try json(directory.appendingPathComponent("home.json")) {
                guard let raw = root as? [String: Any] else { throw HomeFileError("home.json: expected an object.") }
                let version = raw["version"] ?? raw["schemaVersion"]
                guard let number = version as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number == 1 else {
                    throw HomeFileError("home.json: unsupported schema version.")
                }
                guard let items = raw["items"] as? [Any] else { throw HomeFileError("home.json: items must be an array.") }
                var ids = Set<String>()
                snapshot.rows = items.enumerated().map { index, raw in
                    let content: HomeRowContent
                    do {
                        let item = try parseItem(raw)
                        guard ids.insert(item.id).inserted else { throw FieldError(reason: "Duplicate item id.", field: "id") }
                        content = .item(item)
                    } catch let error as FieldError {
                        content = .unreadable(error.reason, error.field)
                    } catch {
                        content = .unreadable("Invalid item.", "item")
                    }
                    return HomeRow(id: index, content: content)
                }
            }
        } catch { snapshot.errors.append(error.localizedDescription) }
        do { snapshot.actions = try readActions() }
        catch { snapshot.errors.append("home-actions.json could not be read.") }
        do {
            if let root = try json(directory.appendingPathComponent("home-status.json")) {
                guard let records = root as? [String: Any] else { throw HomeFileError("Expected an object.") }
                for (id, value) in records {
                    do {
                        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
                        let status = try JSONDecoder().decode(HomeStatus.self, from: data)
                        guard status.sessionId.hasPrefix("local_"), !status.sessionId.dropFirst(6).isEmpty else {
                            throw HomeFileError("Invalid session id.")
                        }
                        snapshot.statuses[id] = status
                    } catch { snapshot.errors.append("home-status.json: unreadable status for \(id).") }
                }
            }
        } catch { snapshot.errors.append("home-status.json could not be read.") }
        return snapshot
    }

    private func json(_ url: URL) throws -> Any? {
        do { return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
    }

    private func readActions() throws -> [String: HomeAction] {
        let url = directory.appendingPathComponent("home-actions.json")
        guard let raw = try json(url) else { return [:] }
        return try JSONDecoder().decode([String: HomeAction].self, from: JSONSerialization.data(withJSONObject: raw))
    }

    func write(_ action: HomeAction.Kind, for id: String) throws {
        // Never replace unreadable actions: they may contain decisions not in memory.
        var actions = try readActions()
        actions[id] = HomeAction(action: action, at: ISO8601DateFormatter().string(from: Date()))
        let data = try JSONEncoder().encode(actions)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".home-actions-\(UUID().uuidString).tmp")
        let destination = directory.appendingPathComponent("home-actions.json")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else { throw HomeFileError("Could not create the actions file.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw HomeFileError("Could not set private permissions on home-actions.json.")
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard Darwin.rename(temporary.path, destination.path) == 0 else {
            throw HomeFileError("Could not save home-actions.json.")
        }
    }

    private struct FieldError: Error {
        let reason: String
        let field: String
    }

    private func parseItem(_ value: Any) throws -> HomeItem {
        guard let raw = value as? [String: Any] else { throw FieldError(reason: "Expected an object.", field: "item") }
        func required(_ object: [String: Any], _ key: String, _ field: String? = nil) throws -> String {
            guard let text = object[key] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw FieldError(reason: "Expected nonempty text.", field: field ?? key)
            }
            return text
        }
        func optional(_ object: [String: Any], _ key: String, _ field: String? = nil) throws -> String? {
            guard let value = object[key] else { return nil }
            guard let text = value as? String else { throw FieldError(reason: "Expected text.", field: field ?? key) }
            return text.isEmpty ? nil : text
        }
        let id = try required(raw, "id")
        let title = try required(raw, "title")
        guard let why = raw["why"] as? [String: Any] else { throw FieldError(reason: "Expected an object.", field: "why") }
        let whyText = try required(why, "text", "why.text")
        guard let route = raw["route"] as? [String: Any] else { throw FieldError(reason: "Expected an object.", field: "route") }
        let parsedRoute: HomeItem.Route
        switch try required(route, "type", "route.type") {
        case "new": parsedRoute = .new(brief: try required(route, "brief", "route.brief"))
        case "existing":
            parsedRoute = .existing(sessionId: try required(route, "sessionId", "route.sessionId"),
                                    message: try required(route, "message", "route.message"))
        default: throw FieldError(reason: "Expected new or existing.", field: "route.type")
        }
        let size = try optional(raw, "size")
        if let size, !["S", "M", "L"].contains(size) { throw FieldError(reason: "Expected S, M, or L.", field: "size") }
        var evidence: [SessionSource] = []
        if let value = raw["evidence"] {
            guard let sources = value as? [Any] else { throw FieldError(reason: "Expected an array.", field: "evidence") }
            for (index, value) in sources.enumerated() {
                let field = "evidence[\(index)]"
                guard let source = value as? [String: Any] else { throw FieldError(reason: "Expected an object.", field: field) }
                evidence.append(SessionSource(id: try required(source, "sessionId", field + ".sessionId"),
                                              title: try optional(source, "title", field + ".title"),
                                              section: try optional(source, "section", field + ".section")))
            }
        }
        return HomeItem(id: id, title: title, why: whyText,
                        source: try optional(why, "source", "why.source"), date: try optional(why, "date", "why.date"),
                        evidence: evidence, outcome: try optional(raw, "outcome"), size: size, route: parsedRoute)
    }
}

private final class HomeDirectoryMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Pulsar.Home.watch", qos: .utility)
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private let home: URL
    private let changed: @Sendable () -> Void

    init(home: URL, changed: @escaping @Sendable () -> Void) {
        self.home = home
        self.changed = changed
        queue.async { [weak self] in self?.arm() }
    }

    deinit {
        pending?.cancel()
        sources.forEach { $0.cancel() }
    }

    private func arm() {
        sources.forEach { $0.cancel() }
        sources = []
        // Parents detect creation or replacement of a missing/watched directory.
        let directory = home.appendingPathComponent(".claude/command-centre")
        let paths = [home, home.appendingPathComponent(".claude"), directory,
                     home.appendingPathComponent(".claude/command-centre.json")]
            + ["home.json", "home-actions.json", "home-status.json"].map { directory.appendingPathComponent($0) }
        for path in paths {
            let descriptor = Darwin.open(path.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete, .revoke], queue: queue)
            source.setCancelHandler { Darwin.close(descriptor) }
            source.setEventHandler { [weak self] in self?.schedule() }
            sources.append(source)
            source.resume()
        }
    }

    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.arm()
            self.changed()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 1, execute: work)
    }
}
