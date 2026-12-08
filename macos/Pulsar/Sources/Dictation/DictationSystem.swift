import AppKit
import ApplicationServices
import Carbon

// MARK: - Global shortcuts

@MainActor
protocol DictationHotkeyRegistering: AnyObject {
    var onEvent: ((DictationAction, Bool) -> Void)? { get set }
    /// Returns false when macOS refuses the shortcut (another app holds it).
    func register(_ action: DictationAction, shortcut: DictationShortcut) -> Bool
    func unregister(_ action: DictationAction)
}

/// Carbon hotkeys with their own signature, so they never collide with push-to-talk's handler.
@MainActor
final class CarbonDictationHotkeys: DictationHotkeyRegistering {
    static let signature: OSType = 0x4F52_4244 // "ORBD"
    var onEvent: ((DictationAction, Bool) -> Void)?
    private var refs: [DictationAction: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?

    func register(_ action: DictationAction, shortcut: DictationShortcut) -> Bool {
        unregister(action)
        guard let carbon = shortcut.carbon else { return true }
        installHandler()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(carbon.key, carbon.modifiers, EventHotKeyID(signature: Self.signature, id: action.hotkeyID),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        refs[action] = ref
        return true
    }

    func unregister(_ action: DictationAction) {
        if let ref = refs.removeValue(forKey: action) { UnregisterEventHotKey(ref) }
        if refs.isEmpty, let handler { RemoveEventHandler(handler); self.handler = nil }
    }

    private func installHandler() {
        guard handler == nil else { return }
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == CarbonDictationHotkeys.signature,
                  let action = DictationAction(hotkeyID: identifier.id) else { return OSStatus(eventNotHandledErr) }
            let hotkeys = Unmanaged<CarbonDictationHotkeys>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { hotkeys.onEvent?(action, pressed) }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}

// MARK: - Accessibility (needed to press Command-V in another app)

@MainActor
protocol AccessibilityTrusting: AnyObject {
    var isTrusted: Bool { get }
    /// Shows the macOS Accessibility prompt. Only called when the person switches dictation on.
    func requestTrust()
    func openSettings()
}

@MainActor
final class SystemAccessibilityTrust: AccessibilityTrusting {
    var isTrusted: Bool { AXIsProcessTrusted() }
    func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Typing into the frontmost app

@MainActor
protocol TextInserting: AnyObject {
    /// Returns nil on success, or a notice to show.
    func insert(_ text: String, pressReturn: Bool) -> String?
}

/// Ported from Comet's TextInjector: put the text on the pasteboard, press Command-V in the
/// frontmost app, then put the person's clipboard back if nothing else changed it.
@MainActor
final class PasteboardTextInserter: TextInserting {
    private let accessibility: any AccessibilityTrusting
    private let preserveClipboard: () -> Bool
    init(accessibility: any AccessibilityTrusting, preserveClipboard: @escaping () -> Bool) {
        self.accessibility = accessibility; self.preserveClipboard = preserveClipboard
    }

    func insert(_ text: String, pressReturn: Bool) -> String? {
        let board = NSPasteboard.general
        guard accessibility.isTrusted else {
            board.clearContents(); board.setString(text, forType: .string)
            return "\(AppName.name) needs Accessibility access to type into other apps. The text is on your clipboard; press Command-V to paste it."
        }
        let saved = preserveClipboard() ? Self.snapshot(board) : nil
        board.clearContents(); board.setString(text, forType: .string)
        let written = board.changeCount
        Self.post(key: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        if pressReturn {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { Self.post(key: CGKeyCode(kVK_Return), flags: []) }
        }
        if let saved {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard board.changeCount == written else { return }
                board.clearContents(); board.writeObjects(saved)
            }
        }
        return nil
    }

    private static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem] {
        (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
    }

    private static func post(key: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cgSessionEventTap)
        }
    }
}

// MARK: - Continuous on-device transcript for hands-free prompting

@MainActor
protocol TranscriptStreaming: AnyObject {
    var transcriptChanged: ((String, Bool) -> Void)? { get set }
    var inputLevelChanged: ((Float) -> Void)? { get set }
    func start() async throws
    func stop()
}

/// The same on-device recogniser push-to-talk uses; audio never leaves the Mac.
@MainActor
final class OnDeviceTranscriptStream: TranscriptStreaming {
    var transcriptChanged: ((String, Bool) -> Void)?
    var inputLevelChanged: ((Float) -> Void)?
    private let recognizer: OnDeviceSpeechRecognizer
    init(micChanged: @escaping (Bool) -> Void) {
        recognizer = OnDeviceSpeechRecognizer(micChanged: micChanged)
        recognizer.transcriptChanged = { [weak self] text, ended in self?.transcriptChanged?(text, ended) }
        recognizer.inputLevelChanged = { [weak self] level in self?.inputLevelChanged?(level) }
    }
    func start() async throws { try await recognizer.start() }
    func stop() { recognizer.cancel() }
}
