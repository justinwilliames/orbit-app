import AppKit
import Combine
import SwiftUI

/// A nonactivating window preserves composer focus through capture and insertion.
@MainActor
final class VoiceInputHUDController {
    private let talk: PushToTalk
    private let makeWindow: () -> NSWindow
    private var window: NSWindow?
    private var subscription: AnyCancellable?
    init(talk: PushToTalk, makeWindow: @escaping () -> NSWindow = {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 368, height: 100),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }) {
        self.talk = talk; self.makeWindow = makeWindow
    }
    func start() {
        guard subscription == nil else { return }
        subscription = Publishers.CombineLatest3(talk.$state, talk.$showsHelp, talk.$notice).dropFirst().sink { [weak self] _ in
            // @Published emits before its value is stored.
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }
    func stop() {
        subscription = nil
        window?.orderOut(nil); window?.contentView = nil; window?.close(); window = nil
    }
    private func refresh() {
        guard subscription != nil else { return }
        guard talk.state != .idle || talk.showsHelp else { window?.orderOut(nil); return }
        let panel: NSWindow
        if let window { panel = window }
        else {
            panel = makeWindow(); window = panel
            panel.contentView = NSHostingView(rootView: VoiceInputHUD(talk: talk))
            panel.setAccessibilityLabel("Push-to-talk")
        }
        if let host = panel.contentView {
            host.invalidateIntrinsicContentSize()
            let size = host.fittingSize
            panel.setContentSize(size)
            if let screen = NSApp.mainWindow?.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                panel.setFrameOrigin(CGPoint(x: visible.midX - size.width / 2, y: visible.minY + 48))
            }
        }
        if !panel.isVisible { UserWindowPresentation.show(panel, activate: false) }
    }
}
