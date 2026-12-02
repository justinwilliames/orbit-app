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
    static let projects = SessionFileIndex(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects"), kind: .transcripts)
    static let desktop = SessionFileIndex(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"), kind: .desktop)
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

    init(root: URL, kind: Kind, capacity: Int = 16_384, watches: Bool = true, fileSystem: SessionIndexFileSystem = .disk) {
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
    func files(cliIDs: Set<String>? = nil) -> [URL] { autoreleasepool { filesOnPool(cliIDs: cliIDs) } }

    private func filesOnPool(cliIDs: Set<String>?) -> [URL] {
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
        var touched = Set<String>()
        for path in changes {
            let target = root.hasPrefix(path + "/") ? root : path
            if fs.isDirectory(target) {
                let prefix = target + "/"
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
        if let cached = selections[cliIDs] { return cached }
        selectionBuilds += 1
        let selected: Set<String>
        if let cliIDs, kind == .transcripts { selected = Set(cliIDs.flatMap { byCLI[$0] ?? [] }) }
        else { selected = paths.keys }
        let result = selected.sorted().map { path in
            _ = paths[path] // candidate access updates LRU recency
            return URL(fileURLWithPath: path, isDirectory: false)
        }
        selections[cliIDs] = result
        return result
    }
    /// Each consumer keeps a revision; one reader cannot consume another's events.
    func changedURLs(since cursor: UInt64) -> (UInt64, [URL]) {
        _ = files(cliIDs: [])
        lock.lock(); defer { lock.unlock() }
        guard cursor != revision else { return (revision, []) }
        return (revision, fileRevisions.filter { $0.value > cursor }.keys.sorted().map { URL(fileURLWithPath: $0, isDirectory: false) })
    }

    /// Old archived desktop entries leave the path index too. A later write event
    /// reintroduces the file, so unarchiving does not require a new tree walk.
    func forget(_ removed: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        guard !removed.isEmpty else { return }
        selections.removeAll()
        for path in removed { paths[path] = nil }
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

