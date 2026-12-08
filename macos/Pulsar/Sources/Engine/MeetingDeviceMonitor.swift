import AVFoundation
import CoreAudio
import CoreMediaIO
import EventKit

/// Reads device/process metadata only. Never opens an input, stream or audio tap.
@MainActor
final class MeetingDeviceMonitor {
    private let controller: MeetingAutoMute
    private var timer: Timer?
    private var running = false
    private var calendarRevision = UUID()
    private var audioListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var cameraListeners: [(CMIOObjectID, CMIOObjectPropertyAddress, CMIOObjectPropertyListenerBlock)] = []
    private var audioKeys: [String] = []
    private var cameraKeys: [String] = []
    private var ownMic = false
    private var ownMicSettling = false
    private var externalBeforeCapture = false
    private var eventStore: EKEventStore?
    private var calendarActive = false
    private var lastCalendarCheck = Date.distantPast
    init(controller: MeetingAutoMute) { self.controller = controller }

    func start() {
        guard !running else { return }; running = true
        controller.calendarChanged = { [weak self] enabled in
            guard let self else { return false }
            let revision = UUID(); self.calendarRevision = revision
            if !enabled { self.eventStore = nil; self.calendarActive = false; self.refresh(); return true }
            let store = EKEventStore()
            // This path runs only after an explicit Settings toggle.
            guard (try? await store.requestFullAccessToEvents()) == true,
                  self.calendarRevision == revision else { return false }
            self.eventStore = store; self.lastCalendarCheck = .distantPast; self.refresh(); return true
        }
        // Restore only previously granted calendar access; launch never prompts.
        if controller.calendarEnabled, EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            eventStore = EKEventStore()
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }
    func stop() {
        running = false; calendarRevision = UUID()
        controller.calendarChanged = nil
        timer?.invalidate(); timer = nil
        for (id, var address, block) in audioListeners { AudioObjectRemovePropertyListenerBlock(id, &address, .main, block) }
        for (id, var address, block) in cameraListeners { CMIOObjectRemovePropertyListenerBlock(id, &address, .main, block) }
        audioListeners = []; cameraListeners = []; audioKeys = []; cameraKeys = []
    }
    func ownMicrophoneChanged(_ running: Bool) {
        if running { externalBeforeCapture = microphoneInUseByOthers(); ownMicSettling = true }
        ownMic = running; refresh()
    }
    static func hasOtherInputProcess(_ pids: [pid_t], ownPID: pid_t) -> Bool { pids.contains { $0 != ownPID } }

    private func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private func scalar(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
    private func list(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32]? {
        var address = address(selector, scope: scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        var values = [UInt32](repeating: 0, count: Int(size) / MemoryLayout<UInt32>.size)
        if values.isEmpty { return [] }
        let status = values.withUnsafeMutableBytes { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!) }
        return status == noErr ? Array(values.prefix(Int(size) / MemoryLayout<UInt32>.size)) : nil
    }
    private func microphoneInUseByOthers() -> Bool {
        guard let device = scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
              device != kAudioObjectUnknown,
              scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 else {
            if !ownMic { ownMicSettling = false }
            return false
        }
        if #available(macOS 14.2, *), let processes = list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            var pids: [pid_t] = []
            var complete = true
            for process in processes {
                guard let running = scalar(process, kAudioProcessPropertyIsRunningInput) else { complete = false; continue }
                guard running == 1 else { continue }
                guard let devices = list(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput),
                      let pid = scalar(process, kAudioProcessPropertyPID) else { complete = false; continue }
                if devices.contains(device) { pids.append(pid_t(bitPattern: pid)) }
            }
            if Self.hasOtherInputProcess(pids, ownPID: getpid()) { return true }
            if complete { return false }
        }
        // Older HALs cannot identify owners. Preserve a meeting that predates our capture.
        return ownMic || ownMicSettling ? externalBeforeCapture : true
    }
    private func cameraAddress(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: selector, mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: UInt32(kCMIOObjectPropertyElementMain))
    }
    private func cameraDevices() -> [CMIOObjectID] {
        var address = cameraAddress(UInt32(kCMIOHardwarePropertyDevices)), size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard !devices.isEmpty else { return [] }
        var used: UInt32 = 0
        let status = devices.withUnsafeMutableBytes { CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, size, &used, $0.baseAddress!) }
        return status == noErr ? devices : []
    }
    private func defaultCamera(_ devices: [CMIOObjectID]) -> CMIOObjectID? {
        // Device discovery does not request camera access; no capture session is created.
        guard let uid = AVCaptureDevice.default(for: .video)?.uniqueID else { return nil }
        return devices.first { id in
            var address = cameraAddress(UInt32(kCMIODevicePropertyDeviceUID)), value: CFString?, used: UInt32 = 0
            let status = CMIOObjectGetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<CFString?>.size), &used, &value)
            return status == noErr && value as String? == uid
        }
    }
    private func cameraRunning(_ id: CMIOObjectID?) -> Bool {
        guard let id else { return false }
        var address = cameraAddress(UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere)), value: UInt32 = 0, used: UInt32 = 0
        return CMIOObjectGetPropertyData(id, &address, 0, nil, 4, &used, &value) == noErr && value != 0
    }
    private func refresh() {
        guard running else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var watches: [(AudioObjectID, AudioObjectPropertySelector)] = [(system, kAudioHardwarePropertyDefaultInputDevice)]
        if let device = scalar(system, kAudioHardwarePropertyDefaultInputDevice), device != 0 {
            watches.append((device, kAudioDevicePropertyDeviceIsRunningSomewhere))
        }
        if #available(macOS 14.2, *) {
            watches.append((system, kAudioHardwarePropertyProcessObjectList))
            for process in list(system, kAudioHardwarePropertyProcessObjectList) ?? [] {
                watches.append((process, kAudioProcessPropertyIsRunningInput))
            }
        }
        let keys = watches.map { "\($0.0):\($0.1)" }
        if keys != audioKeys {
            for (id, var address, block) in audioListeners { AudioObjectRemovePropertyListenerBlock(id, &address, .main, block) }
            audioListeners = []; audioKeys = keys
            for (id, selector) in watches {
                var address = address(selector)
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in Task { @MainActor in self?.refresh() } }
                if AudioObjectAddPropertyListenerBlock(id, &address, .main, block) == noErr { audioListeners.append((id, address, block)) }
            }
        }
        let devices = cameraDevices(), camera = defaultCamera(devices)
        let cameraWatches: [(CMIOObjectID, CMIOObjectPropertySelector)] = [(CMIOObjectID(kCMIOObjectSystemObject), UInt32(kCMIOHardwarePropertyDevices))] + devices.map { ($0, UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere)) }
        let newCameraKeys = cameraWatches.map { "\($0.0):\($0.1)" }
        if newCameraKeys != cameraKeys {
            for (id, var address, block) in cameraListeners { CMIOObjectRemovePropertyListenerBlock(id, &address, .main, block) }
            cameraListeners = []; cameraKeys = newCameraKeys
            for (id, selector) in cameraWatches {
                var address = cameraAddress(selector)
                let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in Task { @MainActor in self?.refresh() } }
                if CMIOObjectAddPropertyListenerBlock(id, &address, .main, block) == noErr { cameraListeners.append((id, address, block)) }
            }
        }
        if eventStore != nil, EKEventStore.authorizationStatus(for: .event) != .fullAccess {
            eventStore = nil; calendarActive = false
        }
        if let store = eventStore, Date().timeIntervalSince(lastCalendarCheck) >= 15 {
            lastCalendarCheck = Date(); let now = Date()
            let events = store.events(matching: store.predicateForEvents(withStart: now.addingTimeInterval(-1), end: now.addingTimeInterval(1), calendars: nil))
            calendarActive = events.contains { !$0.isAllDay && $0.startDate <= now && $0.endDate > now &&
                ($0.attendees?.isEmpty == false) && $0.status != .canceled }
        }
        controller.update(MeetingSignals(microphone: microphoneInUseByOthers(), camera: cameraRunning(camera), calendar: calendarActive))
    }
}
