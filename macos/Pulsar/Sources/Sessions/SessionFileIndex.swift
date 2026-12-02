import Foundation
import CoreServices
import Darwin

/// Small, deterministic LRU: eviction releases values and their path keys immediately.
struct BoundedCache<Key: Hashable, Value> {
    let capacity: Int
    private var storage: [Key: (value: Value, used: UInt64)] = [:]
    private var clock: UInt64 = 0
    init(capacity: Int) { self.capacity = max(1, capacity) }
    var count: Int { storage.count }
    var keys: Set<Key> { Set(storage.keys) }
    subscript(key: Key) -> Value? {
        mutating get {
            guard let hit = storage[key] else { return nil }
            clock &+= 1; storage[key] = (hit.value, clock)
            return hit.value
        }
        set {
            guard let newValue else { storage[key] = nil; return }
            clock &+= 1; storage[key] = (newValue, clock)
            if storage.count > capacity, let oldest = storage.min(by: { $0.value.used < $1.value.used })?.key {
                storage[oldest] = nil
            }
        }
    }
    mutating func retain(keys: Set<Key>) { storage = storage.filter { keys.contains($0.key) } }
    mutating func removeAll() { storage.removeAll(keepingCapacity: false) }
}

/// Injectable shallow directory seam. Never uses FileManager's recursive enumerator
/// or retains NSURL resource-value caches. Tool-result trees are never entered.
struct SessionIndexFileSystem: Sendable {
    var children: @Sendable (String) -> [String]
    var isDirectory: @Sendable (String) -> Bool
    var exists: @Sendable (String) -> Bool
    static let disk = SessionIndexFileSystem(children: { path in
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }, isDirectory: { path in
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }, exists: { path in
        var info = stat()
        return stat(path, &info) == 0
    })
}

/// A bounded path index, seeded once, then changed only by filesystem events.
/// Normal polls copy only matching candidate paths and stat no unrelated transcripts.
final class SessionFileIndex: @unchecked Sendable {
    static let projects = SessionFileIndex(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects"), kind: .transcripts, recency: .standard)
    static let desktop = SessionFileIndex(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"), kind: .desktop, recency: .standard)
    enum Kind { case transcripts, desktop }
    private let root: String
    private let kind: Kind
    private let fs: SessionIndexFileSystem
    private let lock = NSLock()
    private var paths: BoundedCache<String, String>
    private var dirty = Set<String>()
    /// Change log shared by every reader of this index; each reader keeps its own cursor.
    private var generation: UInt64 = 1
    private var changedAt: [String: UInt64] = [:]
    /// Last generation at which changes became unknowable (overflow, directory-level event).
    private var unknownAt: UInt64 = 1
    private var seeded = false
    private var revision: UInt64 = 0
    private var fileRevisions: [String: UInt64] = [:]
    private var byCLI: [String: [String]] = [:]
    private var selections = BoundedCache<Set<String>?, [URL]>(capacity: 16)
    private var watcher: SessionFileEvents?
    private let watches: Bool
    private let maxDepth: Int
    private(set) var fullScans = 0
    private(set) var selectionBuilds = 0

    // The seven-day rule (see SessionRecency). Nil: index every file, as plain path indexes do.
    private let recency: SessionRecency?
    private struct Fact {
        var inode: UInt64 = 0, size: Int64 = -1
        var modified = Date.distantFuture
        /// A desktop record's own activity; nil when the record does not say.
        var activity: Date?
        var session: String
        var cli: String?
        var main = true
        func same(_ other: Fact) -> Bool { inode == other.inode && size == other.size && modified == other.modified }
    }
    private var facts: [String: Fact] = [:]
    private var members: [String: Set<String>] = [:]
    private var eligible = Set<String>()
    private var exceptions = Set<String>()
    /// Copies whose session has another copy with newer activity.
    private var superseded = Set<String>()
    private var newestSelection: [URL]?
    private var seenRecency: UInt64 = 0
    private var nextAgeOut = Date.distantFuture
    private var eligibilityVersion: UInt64 = 1
    private var conversations: [String: (fact: Fact, at: Date?)] = [:]
    private var lastRevalidation = Date.distantPast
    /// Bounded record peeks so far (SessionRecordPeek), for tests and the local event.
    private(set) var peeks = 0

    init(root: URL, kind: Kind, capacity: Int = 16_384, watches: Bool = true, fileSystem: SessionIndexFileSystem = .disk, recency: SessionRecency? = nil) {
        self.recency = recency
        self.root = root.resolvingSymlinksInPath().path
        self.kind = kind; self.fs = fileSystem; self.watches = watches
        self.maxDepth = 6
        self.paths = BoundedCache(capacity: capacity)
    }
    func changed(_ changed: [String]) {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        for path in changed where path == root || path.hasPrefix(root + "/") || root.hasPrefix(path + "/") {
            let relative = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : ""
            let parts = relative.split(separator: "/")
            guard parts.count <= maxDepth, !parts.contains("tool-results") else { continue }
            if let last = parts.last, last.contains("."), !(kind == .transcripts ? path.hasSuffix(".jsonl") : path.hasSuffix(".json")) { continue }
            // A burst is bounded; overflow is reconciled once, never once per poll.
            if dirty.count >= 2048 { dirty = [root]; unknownAt = generation; break }
            dirty.insert(path)
            if path == root || !path.hasPrefix(root + "/") || fs.isDirectory(path) { unknownAt = generation }
            else {
                changedAt[path] = generation
                if changedAt.count > 16_384 { changedAt.removeAll(keepingCapacity: true); unknownAt = generation }
            }
        }
    }
    private func accepted(_ path: String) -> Bool {
        let parts = path.dropFirst(root.count + 1).split(separator: "/")
        guard parts.count <= maxDepth, !parts.contains(where: { $0 == "tool-results" || $0.hasPrefix(".") }) else { return false }
        if kind == .desktop { return path.hasSuffix(".json") }
        // Desktop worktrees can add nested project scopes. Subagents are indexed
        // under their owning CLI id; tool-result directories are always excluded.
        return path.hasSuffix(".jsonl") && parts.count >= 2
    }
    private func walk(_ path: String, depth: Int) {
        guard depth < maxDepth else { return }
        for name in fs.children(path).sorted() where !name.hasPrefix(".") && name != "tool-results" {
            let child = path + "/" + name
            if fs.isDirectory(child) {
                walk(child, depth: depth + 1)
            } else if accepted(child) { paths[child] = child }
        }
    }
    /// Files in the seven-day window, or kept by an exception. `anyAge` is for a file the user
    /// asked for. `newestCopies` leaves out a copy that a newer copy of the same session replaces.
    func files(cliIDs: Set<String>? = nil, anyAge: Bool = false, newestCopies: Bool = false) -> [URL] {
        autoreleasepool { filesOnPool(cliIDs: cliIDs, anyAge: anyAge, newestCopies: newestCopies) }
    }

    private func filesOnPool(cliIDs: Set<String>?, anyAge: Bool, newestCopies: Bool) -> [URL] {
        let recencyVersion = recency?.reloadExceptions() ?? 0
        lock.lock(); defer { lock.unlock() }
        var rebuild = false
        if !seeded {
            rebuild = true
            // Start watching before seeding: writes during the initial walk are reconciled.
            if watches {
                var ancestor = URL(fileURLWithPath: root)
                while !fs.exists(ancestor.path), ancestor.path != "/" { ancestor.deleteLastPathComponent() }
                watcher = SessionFileEvents(roots: [ancestor]) { [weak self] in self?.changed($0) }
            }
            walk(root, depth: 0); fullScans += 1; seeded = true
            watcher?.update(roots: [URL(fileURLWithPath: root)])
        }
        let changes = Array(dirty); dirty.removeAll(keepingCapacity: false)
        var membershipChanged = rebuild
        var touched = Set<String>(), rewalked: [String] = []
        for path in changes {
            let target = root.hasPrefix(path + "/") ? root : path
            if fs.isDirectory(target) {
                let prefix = target + "/"
                rewalked.append(prefix)
                paths.retain(keys: paths.keys.filter { !$0.hasPrefix(prefix) })
                walk(target, depth: target == root ? 0 : target.dropFirst(root.count + 1).split(separator: "/").count)
                membershipChanged = true
            } else if !fs.exists(target) {
                paths.retain(keys: paths.keys.filter { $0 != target && !$0.hasPrefix(target + "/") })
                membershipChanged = true
            } else if accepted(target) {
                if paths[target] == nil { membershipChanged = true }
                paths[target] = target
                touched.insert(target)
            }
        }
        if !changes.isEmpty {
            if kind == .transcripts {
                revision &+= 1
                for path in touched { fileRevisions[path] = revision }
            }
        }
        rebuild = membershipChanged
        if rebuild { selections.removeAll() }
        if rebuild, kind == .transcripts {
            revision &+= 1
            let current = paths.keys
            fileRevisions = fileRevisions.filter { current.contains($0.key) }
            for path in current where fileRevisions[path] == nil || changes.contains(where: { path == $0 || path.hasPrefix($0 + "/") || root.hasPrefix($0 + "/") }) {
                fileRevisions[path] = revision
            }
            byCLI.removeAll(keepingCapacity: false)
            for path in paths.keys {
                let parts = path.dropFirst(root.count + 1).split(separator: "/")
                let cli = parts.count >= 4 && parts[parts.count - 2] == "subagents" ? String(parts[parts.count - 3]) : String(parts.last!.dropLast(6))
                byCLI[cli, default: []].append(path)
            }
        }
        if recency != nil { applyRecency(membership: rebuild, touched: touched, rewalked: rewalked, version: recencyVersion) }
        if anyAge {
            let all = cliIDs.map { ids in Set(ids.flatMap { byCLI[$0] ?? [] }) } ?? paths.keys
            return all.sorted().map { URL(fileURLWithPath: $0, isDirectory: false) }
        }
        if newestCopies, recency != nil {
            if let cached = newestSelection { return cached }
            let result = paths.keys.intersection(eligible).subtracting(superseded).sorted().map { URL(fileURLWithPath: $0, isDirectory: false) }
            newestSelection = result
            return result
        }
        if let cached = selections[cliIDs] { return cached }
        selectionBuilds += 1
        let selected: Set<String>
        if let cliIDs, kind == .transcripts { selected = Set(cliIDs.flatMap { byCLI[$0] ?? [] }) }
        else { selected = paths.keys }
        let result = (recency == nil ? selected : selected.intersection(eligible)).sorted().map { path in
            _ = paths[path] // candidate access updates LRU recency
            return URL(fileURLWithPath: path, isDirectory: false)
        }
        selections[cliIDs] = result
        return result
    }
    // MARK: Seven-day window (caller holds the lock)

    private func readFact(_ path: String, touched: Bool) -> Fact {
        let name = String((path as NSString).lastPathComponent)
        let parts = path.dropFirst(root.count + 1).split(separator: "/")
        let isSubagent = kind == .transcripts && parts.count >= 4 && parts[parts.count - 2] == "subagents"
        var fact = Fact(session: path, main: !isSubagent)
        if kind == .transcripts { fact.cli = isSubagent ? String(parts[parts.count - 3]) : String(name.dropLast(6)) }
        var info = stat()
        guard stat(path, &info) == 0 else { return fact }
        fact.inode = info.st_ino; fact.size = Int64(info.st_size)
        fact.modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        guard kind == .desktop else { return fact }
        let previous = facts[path]
        if let previous, previous.same(fact), previous.activity != nil || !touched { return previous }
        if name.hasPrefix("local_") { fact.session = SessionRecency.bare(String(name.dropLast(5))) }
        peeks += 1
        guard let peek = SessionRecordPeek(path: path) else { return previous ?? fact }
        if let id = peek.sessionID, !id.isEmpty { fact.session = SessionRecency.bare(id) }
        fact.cli = peek.cliID ?? previous?.cli
        // A half-written record must not turn an old session into a new one.
        fact.activity = peek.activity ?? previous?.activity
        return fact
    }
    private func install(_ path: String, touched: Bool) {
        let fact = readFact(path, touched: touched)
        if let old = facts[path], old.session != fact.session { drop(path) }
        facts[path] = fact
        members[fact.session, default: []].insert(path)
        if kind == .transcripts, let cli = fact.cli {
            recency?.transcript(path, cli: cli, recent: recency?.inWindow(fact.modified) == true, touched: touched)
        }
    }
    private func drop(_ path: String) {
        guard let fact = facts.removeValue(forKey: path) else { return }
        members[fact.session]?.remove(path)
        if members[fact.session]?.isEmpty == true { members[fact.session] = nil }
        eligible.remove(path); exceptions.remove(path); superseded.remove(path); conversations[path] = nil
        newestSelection = nil
        if kind == .transcripts, let cli = fact.cli { recency?.transcript(path, cli: cli, recent: false, touched: false) }
    }
    /// The newest conversation entry in an out-of-window record's recently modified transcripts.
    /// File dates alone are not activity: background rewrites touch old transcripts too.
    private func conversation(_ cli: String) -> Date? {
        guard let recency else { return nil }
        var candidates: [(path: String, fact: Fact)] = []
        for path in recency.recentTranscriptPaths(cli) {
            var info = stat()
            guard stat(path, &info) == 0 else { continue }
            var fact = Fact(session: path, main: !path.contains("/subagents/"))
            fact.inode = info.st_ino; fact.size = Int64(info.st_size)
            fact.modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            candidates.append((path, fact))
        }
        candidates.sort { $0.fact.main != $1.fact.main ? $0.fact.main : $0.fact.modified > $1.fact.modified }
        return candidates.prefix(4).compactMap { path, fact -> Date? in
            if let hit = conversations[path], hit.fact.same(fact) { return hit.at }
            let at = RecentTranscripts.recentActivity(in: URL(fileURLWithPath: path))
            conversations[path] = (fact, at)
            return at
        }.max()
    }
    /// Decide one session. Returns true when its files joined or left the window.
    private func evaluate(_ session: String, kept: Set<String>, dormant: Set<String>) -> Bool {
        guard let recency, let paths = members[session] else { return false }
        let rows = paths.map { ($0, facts[$0]!) }
        var isKept: Bool
        var last: Date
        if kind == .desktop {
            let clis = Set(rows.compactMap(\.1.cli))
            isKept = kept.contains(session) || !clis.isDisjoint(with: kept)
            last = rows.map { $0.1.activity ?? $0.1.modified }.max()!
            if !isKept, !recency.inWindow(last), let woken = clis.compactMap({ conversation($0) }).max() { last = max(last, woken) }
            let newest = rows.compactMap(\.1.activity).max()
            for (path, fact) in rows {
                let old = newest.map { newest in fact.activity.map { $0 < newest } == true } == true
                if old ? superseded.insert(path).inserted : superseded.remove(path) != nil { newestSelection = nil }
            }
        } else {
            let fact = rows[0].1
            isKept = fact.main && kept.contains(fact.cli ?? "")
            last = fact.cli.map { dormant.contains($0) } == true ? .distantPast : fact.modified
        }
        let allowed = isKept || recency.inWindow(last)
        if allowed, !isKept, last != .distantFuture { nextAgeOut = min(nextAgeOut, last.addingTimeInterval(SessionRecency.window)) }
        if isKept { exceptions.formUnion(paths) } else { exceptions.subtract(paths) }
        let before = paths.intersection(eligible)
        guard allowed ? before.count != paths.count : !before.isEmpty else { return false }
        if allowed {
            eligible.formUnion(paths)
            // A transcript that joins counts as changed for every consumer's cursor.
            if kind == .transcripts { revision &+= 1; for path in paths.subtracting(before) { fileRevisions[path] = revision } }
        } else { eligible.subtract(paths) }
        return true
    }
    private func applyRecency(membership: Bool, touched: Set<String>, rewalked: [String], version: UInt64) {
        guard let recency else { return }
        let now = recency.clock()
        var joined = Set<String>(), affected = Set<String>()
        func reinstall(_ path: String, touched: Bool) {
            if let old = facts[path]?.session { affected.insert(old) } else { joined.insert(path) }
            install(path, touched: touched)
            if let session = facts[path]?.session { affected.insert(session) }
        }
        if membership {
            let current = paths.keys
            for path in facts.keys where !current.contains(path) { affected.insert(facts[path]!.session); drop(path) }
            for path in current {
                if facts[path] == nil || touched.contains(path) { reinstall(path, touched: touched.contains(path)) }
                // A directory event names no file: compare the stamps below it once.
                else if rewalked.contains(where: path.hasPrefix) { reinstall(path, touched: false) }
            }
        } else { for path in touched where facts[path] != nil { reinstall(path, touched: true) } }
        // A capped watcher cannot promise an event for a woken file.
        if watcher?.requiresPeriodicValidation == true, now.timeIntervalSince(lastRevalidation) >= 1 {
            lastRevalidation = now
            for path in facts.keys where !eligible.contains(path) { reinstall(path, touched: false) }
        }
        let latest = max(version, recency.currentVersion)
        let all = latest != seenRecency || now > nextAgeOut
        guard all || !affected.isEmpty else { return }
        let kept = kind == .desktop ? recency.keptRefs : recency.keptTranscriptIDs
        let dormant = kind == .desktop ? [] : recency.dormantCLIs
        seenRecency = latest
        let sessions: [String]
        if all { nextAgeOut = .distantFuture; sessions = Array(members.keys) }
        else { sessions = Array(affected) }
        var changed = false, flipped = false
        for session in sessions {
            let known = members[session]?.contains { !joined.contains($0) } == true
            if evaluate(session, kept: kept, dormant: dormant) { changed = true; if known { flipped = true } }
        }
        if changed { selections.removeAll(); newestSelection = nil }
        if flipped { eligibilityVersion &+= 1 }
        if kind == .desktop, changed || all {
            var active = Set<String>(), asleep = Set<String>(), keptCLIs = Set<String>()
            for (path, fact) in facts {
                guard let cli = fact.cli else { continue }
                if eligible.contains(path) { active.insert(cli) } else { asleep.insert(cli) }
                if exceptions.contains(path) { keptCLIs.insert(cli) }
            }
            recency.publish(keptCLIs: keptCLIs, dormant: asleep.subtracting(active))
        }
    }
    /// Changes when a known file joins or leaves the window (woken, aged out, exception added or removed).
    func windowVersion() -> UInt64 { _ = files(cliIDs: []); return lock.withLock { eligibilityVersion } }
    /// When the next file leaves the window, if nothing else happens first.
    var ageOut: Date? { lock.withLock { nextAgeOut == .distantFuture ? nil : nextAgeOut } }
    /// True when an exception, not age, keeps this file.
    func isException(_ path: String) -> Bool { lock.withLock { exceptions.contains(path) } }

    /// Each consumer keeps a revision; one reader cannot consume another's events.
    func changedURLs(since cursor: UInt64) -> (UInt64, [URL]) {
        _ = files(cliIDs: [])
        lock.lock(); defer { lock.unlock() }
        guard cursor != revision else { return (revision, []) }
        return (revision, fileRevisions.filter { $0.value > cursor && (recency == nil || eligible.contains($0.key)) }.keys.sorted().map { URL(fileURLWithPath: $0, isDirectory: false) })
    }

    /// Old archived desktop entries leave the path index too. A later write event
    /// reintroduces the file, so unarchiving does not require a new tree walk.
    func forget(_ removed: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        guard !removed.isEmpty else { return }
        selections.removeAll()
        for path in removed { paths[path] = nil; drop(path) }
        if kind == .transcripts { byCLI = byCLI.mapValues { $0.filter { !removed.contains($0) } }.filter { !$0.value.isEmpty } }
    }
    /// Wait for the bounded vnode bootstrap, whose registration reconciliation
    /// must be outside a steady-state measurement. FSEvents needs no bootstrap.
    func waitForFileEvents() async {
        let current = lock.withLock { watcher }
        await current?.waitForFileEvents()
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return paths.count }

    /// Files changed after `since`, when a live watcher can vouch for that; otherwise nil and the
    /// caller must revalidate every file. Returns the cursor to pass next time.
    func changes(since: UInt64) -> (paths: Set<String>?, cursor: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard watches, let watcher, !watcher.requiresPeriodicValidation, since >= unknownAt else { return (nil, generation) }
        if since == generation { return ([], generation) }
        return (Set(changedAt.lazy.filter { $0.value > since }.map(\.key)), generation)
    }
}

/// Recursive filesystem notifications, including files created after launch. No polling.
final class SessionFileEvents: @unchecked Sendable {
    private final class Callback {
        let changed: @Sendable ([String]) -> Void
        let roots: [String]
        init(_ changed: @escaping @Sendable ([String]) -> Void, roots: [String]) { self.changed = changed; self.roots = roots }
    }
    private var stream: FSEventStreamRef?
    private let changed: @Sendable ([String]) -> Void
    private var fallback = false
    private let reliabilityLock = NSLock()
    private var limited = false
    /// FSEvents or a complete vnode set validates unchanged files without polling.
    /// A capped/failed vnode registration retains periodic reconciliation.
    var requiresPeriodicValidation: Bool {
        guard fallback else { return false }
        reliabilityLock.lock(); defer { reliabilityLock.unlock() }
        return limited
    }
    private func registrationLimited() {
        reliabilityLock.lock(); limited = true; reliabilityLock.unlock()
    }
    private var sources: [String: (UInt64, DispatchSourceFileSystemObject)] = [:]
    private let queue = DispatchQueue(label: "Pulsar.sessions.vnodes", qos: .utility)
    init(roots: [URL], changed: @escaping @Sendable ([String]) -> Void) {
        self.changed = changed
        let callback = Callback(changed, roots: roots.map(\.path))
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Callback>.fromOpaque(info).retain()
                return info
            }, release: { info in
                if let info { Unmanaged<Callback>.fromOpaque(info).release() }
            }, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
            let recovery = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
            if (0..<count).contains(where: { flags[$0] & recovery != 0 }) { callback.changed(callback.roots) }
            else { callback.changed(unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []) }
        }, &context, roots.map(\.path) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.05, FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "Pulsar.sessions.files", qos: .utility))
            fallback = !FSEventStreamStart(stream)
        } else {
            fallback = true
        }
    }
    /// Bounded vnode fallback. Seed shallow directories once; reconcile just the
    /// directory that emitted an event. Never recurse through tool-result trees.
    private var preparedRoots = Set<String>()
    func update(roots: [URL]) {
        guard fallback else { return }
        let requested = roots.map(\.path)
        queue.async { [weak self] in
            guard let self else { return }
            for path in requested {
                if FileManager.default.fileExists(atPath: path) {
                    if self.preparedRoots.insert(path).inserted {
                        self.watch(path, depth: 0)
                        // Reconcile the registration window: a file may have been
                        // created after the initial read but before vnode setup.
                        self.changed([path])
                    }
                } else {
                    var ancestor = URL(fileURLWithPath: path)
                    while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" { ancestor.deleteLastPathComponent() }
                    let registered = self.sources[ancestor.path] != nil
                    self.watch(ancestor.path, depth: 6, missingRoot: path)
                    // Intermediate folders may appear between finding the nearest
                    // ancestor and arming its vnode. Reconcile this registration
                    // window once, just as we do for an existing root above.
                    if !registered, self.sources[ancestor.path] != nil { self.changed([path]) }
                }
            }
        }
    }
    func waitForFileEvents() async {
        guard fallback else { return }
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
    private func watch(_ path: String, depth: Int, missingRoot: String? = nil) {
        guard depth <= 6 else { return }
        guard sources.count < 4096 else { registrationLimited(); return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return }
        let directory = isDirectory.boolValue
        let identity = ((try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        if sources[path]?.0 == identity { return }
        sources.removeValue(forKey: path)?.1.cancel()
        let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { registrationLimited(); return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let flags = source.data
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                self.sources.removeValue(forKey: path)?.1.cancel()
                self.preparedRoots.remove(path)
            }
            self.changed([missingRoot ?? path])
            if let missingRoot {
                self.update(roots: [URL(fileURLWithPath: missingRoot)])
            } else if directory { self.watchChildren(path, depth: depth) }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        sources[path] = (identity, source); source.resume()
        if directory, missingRoot == nil { watchChildren(path, depth: depth) }
    }
    private func watchChildren(_ path: String, depth: Int) {
        guard depth < 6 else { return }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        let children = Set(names.map { path + "/" + $0 })
        for key in sources.keys where key.hasPrefix(path + "/") && !children.contains(path + "/" + String(key.dropFirst(path.count + 1).split(separator: "/").first ?? "")) {
            sources.removeValue(forKey: key)?.1.cancel()
        }
        for name in names.sorted() where !name.hasPrefix(".") && name != "tool-results" {
            let child = path + "/" + name
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: child, isDirectory: &directory) else { continue }
            if directory.boolValue || name.hasSuffix(".jsonl") || name.hasSuffix(".json") { watch(child, depth: depth + 1) }
        }
    }
    deinit {
        sources.values.forEach { $0.1.cancel() }
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }
}

