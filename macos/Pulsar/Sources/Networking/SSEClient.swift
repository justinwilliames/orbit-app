import Foundation
import SwiftUI

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected

    var color: Color { switch self { case .connected: DesignTokens.done; case .connecting: DesignTokens.waiting; case .disconnected: DesignTokens.danger } }
    var label: String { switch self { case .connected: "Connected"; case .connecting: "Connecting"; case .disconnected: "Disconnected" } }
}

/// Decode on the serial network queue; the main actor only applies ready-to-render values.
enum SSEEvent {
    struct MeetingLine {
        let id: String
        let text: String
        let category: String?
        let session: String?
        let sessionRef: String?
    }
    case state(QueueStatusResponse)
    case voiceActive(VoiceActiveEvent)
    case pause(PauseStateEvent)
    case history(HistoryEntry, MeetingLine?)
    case settings(DaemonSettings)
    case drones([String: String])

    static func decode(name: String, data: Data) -> SSEEvent? {
        let decoder = JSONDecoder()
        switch name {
        case "state": return (try? decoder.decode(QueueStatusResponse.self, from: data)).map(Self.state)
        case "voice_active": return (try? decoder.decode(VoiceActiveEvent.self, from: data)).map(Self.voiceActive)
        case "pause_state": return (try? decoder.decode(PauseStateEvent.self, from: data)).map(Self.pause)
        case "settings": return (try? decoder.decode(DaemonSettings.self, from: data)).map(Self.settings)
        case "drones_in_flight": return (try? decoder.decode(DronesInFlightEvent.self, from: data)).map { .drones($0.drones) }
        case "history_update":
            guard let entry = try? decoder.decode(HistoryEntry.self, from: data) else { return nil }
            var meeting: MeetingLine?
            if entry.status == "muted (meeting)", let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                meeting = MeetingLine(id: entry.id, text: entry.text, category: raw["agent"] as? String,
                    session: raw["session"] as? String, sessionRef: raw["session_ref"] as? String)
            }
            return .history(entry, meeting)
        default: return nil
        }
    }

    /// Superseded snapshots may be replaced. Speech transitions and history remain ordered
    /// and lossless, including a speak+idle pair arriving within the same 250ms batch.
    var coalescingKey: String? {
        switch self {
        case .state: return "state"
        case .pause: return "pause"
        case .settings: return "settings"
        case .drones: return "drones"
        case .voiceActive, .history: return nil
        }
    }
}

final class SSEClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias UpdateHandler = @MainActor ([SSEEvent], ConnectionStatus?) -> Void
    private let url: URL
    private let onUpdate: UpdateHandler
    // Every mutable transport field belongs to this queue, including connect/disconnect,
    // reconnects, delegate callbacks, parser state and batch cancellation.
    private let queue = DispatchQueue(label: "team.yourorbit.pulsar.sse", qos: .utility)
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var retryCount = 0
    private var isRunning = false
    private var generation = UUID()
    private var pending: [SSEEvent] = []
    private var pendingStatus: ConnectionStatus?
    private var delivery: DispatchWorkItem?
    private let maxBackoff: TimeInterval

    /// The app's own daemon runs in the same process, so a refused loopback connection means it is
    /// still starting. Retrying every second keeps the UI from missing whole lines after a relaunch:
    /// on 8 Dec 2026 a 16 second backoff left it disconnected for all of a line Nebula spoke.
    static func maxBackoff(for url: URL) -> TimeInterval {
        ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "") ? 1 : 30
    }

    init(url: URL, onUpdate: @escaping UpdateHandler) {
        self.url = url; self.onUpdate = onUpdate
        self.maxBackoff = Self.maxBackoff(for: url)
        super.init()
    }

    func connect() {
        queue.async { [self] in
            guard !isRunning else { return }
            isRunning = true
            startConnection()
        }
    }
    func disconnect() {
        queue.async { [self] in
            isRunning = false
            generation = UUID()
            task?.cancel(); task = nil
            session?.invalidateAndCancel(); session = nil
            buffer.removeAll(); pending.removeAll()
            delivery?.cancel(); delivery = nil
            pendingStatus = .disconnected
            scheduleDelivery()
        }
    }
    private func startConnection() {
        guard isRunning else { return }
        pendingStatus = .connecting; scheduleDelivery()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = .infinity
        config.timeoutIntervalForResource = .infinity
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        delegates.underlyingQueue = queue
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegates)
        // Re-read the token after reconnects, including a daemon that just minted it.
        var request = DaemonAPI.authorized(url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        task = session?.dataTask(with: request)
        task?.resume()
    }
    private func scheduleReconnect() {
        guard isRunning else { return }
        // A rejected response and didComplete may both report the same disconnect.
        task?.cancel(); task = nil
        session?.invalidateAndCancel(); session = nil
        pendingStatus = .disconnected; scheduleDelivery()
        let delay = min(pow(2.0, Double(retryCount)), maxBackoff)
        retryCount += 1
        generation = UUID()
        let expected = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning, self.generation == expected else { return }
            self.buffer.removeAll()
            self.startConnection()
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard session === self.session else { completionHandler(.cancel); return }
        if let http = response as? HTTPURLResponse, http.statusCode == 200 {
            pendingStatus = .connected; scheduleDelivery()
            retryCount = 0
            completionHandler(.allow)
        } else {
            completionHandler(.cancel); scheduleReconnect()
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard session === self.session else { return }
        receive(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard session === self.session else { return }
        scheduleReconnect()
    }

    /// The transport and fixture driver share the exact framing/decoding/batching path.
    func receive(_ data: Data) {
        queue.async { [self] in
            buffer.append(data)
            processBuffer()
        }
    }
    private func processBuffer() {
        dispatchPrecondition(condition: .notOnQueue(.main))
        // Work on bytes so a chunk ending midway through a UTF-8 scalar is retained.
        while let boundary = buffer.range(of: Data([10, 10])) {
            let message = String(decoding: buffer[..<boundary.lowerBound], as: UTF8.self)
            buffer.removeSubrange(..<boundary.upperBound)
            var name = "message"
            var lines: [String] = []
            for line in message.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("event:") { name = line.dropFirst(6).trimmingCharacters(in: .whitespaces) }
                else if line.hasPrefix("data:") { lines.append(String(line.dropFirst(5)).trimmingCharacters(in: .init(charactersIn: " "))) }
            }
            guard !lines.isEmpty, let event = SSEEvent.decode(name: name, data: Data(lines.joined(separator: "\n").utf8)) else { continue }
            if name == "state" { retryCount = 0 }
            if let key = event.coalescingKey { pending.removeAll { $0.coalescingKey == key } }
            pending.append(event)
            switch event {
            case .voiceActive, .pause:
                // Audio clocks cannot wait behind the 250ms state coalescer.
                // Flush preceding events too, preserving wire order.
                delivery?.cancel(); delivery = nil
                deliverPending()
            default: scheduleDelivery()
            }
        }
    }
    private func deliverPending() {
        let events = pending, status = pendingStatus
        pending.removeAll(keepingCapacity: true); pendingStatus = nil; delivery = nil
        let update = onUpdate
        DispatchQueue.main.async { update(events, status) }
    }
    private func scheduleDelivery() {
        guard delivery == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.deliverPending() }
        delivery = work
        queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    }
}
