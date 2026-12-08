import AppKit
import SwiftUI

/// Inline module details never create another window. Observe dismissal without
/// swallowing the click destined for another control or neighbouring module.
struct ModuleDetailDismissal: NSViewRepresentable {
    var dismiss: () -> Void
    func makeNSView(context: Context) -> Probe { let view = Probe(); view.dismiss = dismiss; return view }
    func updateNSView(_ view: Probe, context: Context) { view.dismiss = dismiss }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var dismiss: () -> Void = {}
        private var monitor: Any?
        private var observers: [NSObjectProtocol] = []
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return event }
                    return self.handle(event)
                }
            }
            for (name, object) in [(NSWindow.didResignKeyNotification, window as AnyObject),
                                   (NSApplication.didResignActiveNotification, NSApp as AnyObject)] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismiss() }
                })
            }
        }
        func handle(_ event: NSEvent) -> NSEvent? {
            guard let window else { return event }
            if event.type == .keyDown {
                guard event.window === window, event.keyCode == 53 else { return event }
                dismiss()
                return nil
            }
            if event.window !== window || !bounds.contains(convert(event.locationInWindow, from: nil)) { dismiss() }
            return event
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

enum LiveMapDetailLayout {
    static func frame(anchor: CGRect, container: CGSize, topInset: CGFloat = 48) -> CGRect {
        let top = min(max(8, topInset), max(8, container.height - 8))
        let safe = CGRect(x: 8, y: top, width: max(0, container.width - 16), height: max(0, container.height - top - 8))
        let size = CGSize(width: min(296, safe.width), height: min(280, safe.height))
        let preferredX = anchor.maxX + 16 + size.width <= safe.maxX ? anchor.maxX + 16 : anchor.minX - size.width - 16
        return CGRect(x: min(safe.maxX - size.width, max(safe.minX, preferredX)),
                      y: min(safe.maxY - size.height, max(safe.minY, anchor.midY - size.height / 2)),
                      width: size.width, height: size.height)
    }
}
