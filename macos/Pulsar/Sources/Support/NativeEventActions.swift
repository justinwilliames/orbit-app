import AppKit
import ObjectiveC.runtime

/// Covers AppKit controls, alert buttons, menus and their keyboard equivalents.
/// SwiftUI-owned targets already use EventButton, so they are excluded here.
@MainActor enum NativeEventActions {
    private static var installed = false
    static var events = LocalEvents.shared
    static func install() {
        guard !installed else { return }; installed = true
        if let original = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.sendAction(_:to:from:))),
           let replacement = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.events_sendAction(_:to:from:))) {
            method_exchangeImplementations(original, replacement)
        }
        // AppKit catches layout exceptions before calling reportException. Capture
        // there as well, before CrashOnExceptions makes its original method trap.
        if let original = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.reportException(_:))),
           let replacement = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.events_reportException(_:))) {
            method_exchangeImplementations(original, replacement)
        }
    }
}

extension NSApplication {
    @objc fileprivate func events_sendAction(_ action: Selector, to target: Any?, from sender: Any?) -> Bool {
        let owner = target ?? self.target(forAction: action, to: target, from: sender)
        let ownerClass = owner.map { String(reflecting: type(of: $0)) } ?? "responder"
        if (sender is NSButton || sender is NSMenuItem), !ownerClass.contains("SwiftUI") {
            let route = (sender as? NSMenuItem)?.representedObject as? String
            let controlID = (sender as? NSView)?.identifier?.rawValue ?? (sender as? NSButton).map { "tag:\($0.tag)" }
            let id = ownerClass + "." + NSStringFromSelector(action)
            EventAction.perform(id, surface: sender is NSMenuItem ? "menu" : "appkit", target: route ?? controlID, events: NativeEventActions.events) {}
        }
        return events_sendAction(action, to: target, from: sender)
    }
    @objc fileprivate func events_reportException(_ exception: NSException) {
        ExceptionCapture.shared.capture(exception)
        events_reportException(exception)
    }
}

/// Latest visible presentation, cached without consulting AppKit from the audio worker.
final class EventPresentation: @unchecked Sendable {
    static let shared = EventPresentation()
    private let lock = NSLock()
    private var modules: Set<String> = []
    func set(_ id: String, visible: Bool) {
        lock.lock(); defer { lock.unlock() }
        if visible { modules.insert(id) } else { modules.remove(id) }
    }
    var speechSurface: String { lock.lock(); defer { lock.unlock() }; return modules.isEmpty ? "audio-only" : "module" }
}
