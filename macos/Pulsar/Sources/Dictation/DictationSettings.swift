import Carbon
import Foundation

/// Orbit Dictation types speech into the frontmost app. Ported from the Comet dictation app
/// (MIT; Copyright (c) 2026 Sophiie AI Pty Ltd, original Whispur project; Copyright (c) 2026
/// Justin Williames). Everything is off until the person switches it on in Settings.
enum DictationSettings {
    static let enabledKey = "dictation.enabled"
    static let handsFreeEnabledKey = "dictation.handsFree.enabled"
    static let handsFreeSendsKey = "dictation.handsFree.pressReturn"
    static let preserveClipboardKey = "dictation.preserveClipboard"
    static func shortcutKey(_ action: DictationAction) -> String { "dictation.shortcut.\(action.rawValue)" }

    static func enabled(in defaults: UserDefaults) -> Bool { defaults.bool(forKey: enabledKey) }
    static func handsFreeEnabled(in defaults: UserDefaults) -> Bool { defaults.bool(forKey: handsFreeEnabledKey) }
    static func handsFreeSends(in defaults: UserDefaults) -> Bool { defaults.bool(forKey: handsFreeSendsKey) }
    static func preserveClipboard(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preserveClipboardKey) as? Bool ?? true
    }
    static func shortcut(_ action: DictationAction, in defaults: UserDefaults) -> DictationShortcut {
        defaults.string(forKey: shortcutKey(action)).flatMap(DictationShortcut.init(rawValue:)) ?? action.defaultShortcut
    }
}

/// The three global shortcuts. Raw values double as Carbon hotkey ids.
enum DictationAction: String, CaseIterable, Identifiable {
    case hold, toggle, handsFree
    var id: String { rawValue }
    var hotkeyID: UInt32 { switch self { case .hold: 1; case .toggle: 2; case .handsFree: 3 } }
    init?(hotkeyID: UInt32) { guard let match = Self.allCases.first(where: { $0.hotkeyID == hotkeyID }) else { return nil }; self = match }
    var title: String {
        switch self {
        case .hold: "Hold to talk"
        case .toggle: "Press to start and stop"
        case .handsFree: "Hands-free prompting on or off"
        }
    }
    var defaultShortcut: DictationShortcut {
        switch self {
        case .hold: .controlOptionSpace
        case .toggle: .controlOptionD
        case .handsFree: .controlOptionH
        }
    }
}

/// Preset shortcuts, as Comet offered presets rather than a free key recorder.
/// Carbon hotkeys need no Accessibility permission and report key-up for hold-to-talk.
enum DictationShortcut: String, CaseIterable, Identifiable {
    case off, controlOptionSpace, controlOptionD, controlOptionH, commandShiftSpace, f5, f6, f7, f8
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Off"
        case .controlOptionSpace: "Control + Option + Space"
        case .controlOptionD: "Control + Option + D"
        case .controlOptionH: "Control + Option + H"
        case .commandShiftSpace: "Command + Shift + Space"
        case .f5: "F5"
        case .f6: "F6"
        case .f7: "F7"
        case .f8: "F8"
        }
    }
    /// Carbon key code and modifier mask; nil when off.
    var carbon: (key: UInt32, modifiers: UInt32)? {
        switch self {
        case .off: nil
        case .controlOptionSpace: (UInt32(kVK_Space), UInt32(controlKey | optionKey))
        case .controlOptionD: (UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey))
        case .controlOptionH: (UInt32(kVK_ANSI_H), UInt32(controlKey | optionKey))
        case .commandShiftSpace: (UInt32(kVK_Space), UInt32(cmdKey | shiftKey))
        case .f5: (UInt32(kVK_F5), 0)
        case .f6: (UInt32(kVK_F6), 0)
        case .f7: (UInt32(kVK_F7), 0)
        case .f8: (UInt32(kVK_F8), 0)
        }
    }
}
