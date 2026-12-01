import AppKit
import SwiftUI

struct UnifiedToolbar: NSViewRepresentable {
    let title: String
    let navigation: AnyView
    let trailing: AnyView

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.views = [navigation, trailing]
        DispatchQueue.main.async { [weak nsView] in
            guard let window = nsView?.window else { return }
            window.title = title
            coordinator.install(on: window)
        }
    }

    final class Coordinator: NSObject, NSToolbarDelegate {
        var views: [AnyView] = []
        private var hosts: [Int: NSHostingView<AnyView>] = [:]
        private var widths: [Int: NSLayoutConstraint] = [:]
        private let identifiers = ["Pulsar.areas", "Pulsar.controls"].map { NSToolbarItem.Identifier($0) }
        private var toolbar: NSToolbar?

        func install(on window: NSWindow) {
            if toolbar == nil {
                let toolbar = NSToolbar(identifier: "Pulsar.navigation")
                toolbar.delegate = self
                toolbar.displayMode = .iconOnly
                toolbar.allowsUserCustomization = false
                toolbar.centeredItemIdentifier = identifiers[0]
                self.toolbar = toolbar
                window.toolbar = toolbar
                window.toolbarStyle = .unified
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
            }
            for (index, host) in hosts {
                host.rootView = views[index]
                // fittingSize includes the old width constraint; use the new content's
                // intrinsic width so a newly appearing or growing badge gets space.
                host.invalidateIntrinsicContentSize()
                let size = host.intrinsicContentSize
                widths[index]?.constant = size.width
                host.frame.size = size
            }
        }
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace, identifiers[0], .flexibleSpace, identifiers[1]]
        }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
            guard let index = identifiers.firstIndex(of: identifier) else { return nil }
            let host = NSHostingView(rootView: views[index])
            host.frame.size = host.fittingSize
            host.sizingOptions = [.intrinsicContentSize]
            host.setContentCompressionResistancePriority(.required, for: .horizontal)
            host.setContentHuggingPriority(.required, for: .horizontal)
            let width = host.widthAnchor.constraint(equalToConstant: host.fittingSize.width)
            width.isActive = true
            widths[index] = width
            hosts[index] = host
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = ["Areas", "Controls"][index]
            item.view = host
            item.isBordered = false
            item.visibilityPriority = index == 1 ? .standard : .high
            return item
        }
    }
}
