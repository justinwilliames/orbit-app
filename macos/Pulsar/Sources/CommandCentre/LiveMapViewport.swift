import AppKit
import Combine
import QuartzCore
import SwiftUI

@MainActor
final class LiveMapViewport: ObservableObject {
    @Published private(set) var transform = LiveMapTransform()
    @Published private(set) var fitScale: CGFloat = 1
    private var timer: Timer?
    private var generation = UUID()
    private var zoomDestination: LiveMapTransform?
    private struct FitKey: Equatable { var signature: [String]; var viewport: CGRect }
    private var lastFit: (key: FitKey, value: LiveMapTransform)?
    private(set) var fitComputations = 0
    var zoom: CGFloat { transform.scale / max(0.0001, fitScale) }
    func fitted(scene: LiveMapScene, viewport: CGRect) -> LiveMapTransform {
        let key = FitKey(signature: scene.signature, viewport: viewport)
        let destination: LiveMapTransform
        if let cached = lastFit, cached.key == key { destination = cached.value }
        else {
            destination = LiveMapTransform.fit(scene: scene, in: viewport)
            lastFit = (key, destination); fitComputations += 1
        }
        return destination
    }
    func fit(scene: LiveMapScene, viewport: CGRect, animated: Bool) {
        applyFit(fitted(scene: scene, viewport: viewport), animated: animated)
    }
    private func applyFit(_ destination: LiveMapTransform, animated: Bool) {
        if fitScale != destination.scale { fitScale = destination.scale }
        animate(to: destination, enabled: animated)
    }
    func update(scene: LiveMapScene, viewport: CGRect, animated: Bool) {
        if !transform.userAdjusted { fit(scene: scene, viewport: viewport, animated: animated) }
    }
    func update(fitted destination: LiveMapTransform, animated: Bool) {
        if !transform.userAdjusted { applyFit(destination, animated: animated) }
    }
    func pan(_ delta: CGSize) { stop(); transform.pan(delta) }
    func zoom(_ factor: CGFloat, at point: CGPoint, animated: Bool = false) {
        var destination = zoomDestination ?? transform
        destination.zoom(factor, at: point, fitScale: fitScale)
        animate(to: destination, enabled: animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if animated { zoomDestination = destination }
    }
    func setZoom(_ value: CGFloat, at point: CGPoint, animated: Bool = false) {
        let pendingZoom = (zoomDestination ?? transform).scale / max(0.0001, fitScale)
        zoom(value / pendingZoom, at: point, animated: animated)
    }
    func jump(to node: LiveMapScene.Node, scene: LiveMapScene, viewport: CGRect) {
        var destination = transform
        destination.scale = max(fitScale, min(fitScale * 3, 1))
        let item = scene.presentation(scale: destination.scale, zoom: destination.scale / max(0.0001, fitScale)).nodes.first { $0.node.id == node.id }
        let anchor = item.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) } ?? node.centre
        destination.offset = CGPoint(x: viewport.midX - anchor.x * destination.scale, y: viewport.midY - anchor.y * destination.scale)
        destination.userAdjusted = true
        animate(to: destination, enabled: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
    func coast(velocity: CGSize) {
        stop()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        var velocity = velocity
        guard hypot(velocity.width, velocity.height) > 20 else { return }
        let token = generation
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.transform.pan(CGSize(width: velocity.width / 12, height: velocity.height / 12))
                velocity.width *= pow(0.88, 5); velocity.height *= pow(0.88, 5)
                if hypot(velocity.width, velocity.height) < 5 { self.stop() }
            }
        }
    }
    private func animate(to destination: LiveMapTransform, enabled: Bool) {
        stop()
        guard transform != destination else { return }
        guard enabled else { transform = destination; return }
        let from = transform, began = CACurrentMediaTime(), token = generation
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                let t = min(1, (CACurrentMediaTime() - began) / 0.24), ease = CGFloat(1 - pow(1 - t, 3))
                self.transform = LiveMapTransform(scale: from.scale + (destination.scale - from.scale) * ease,
                    offset: CGPoint(x: from.offset.x + (destination.offset.x - from.offset.x) * ease,
                                    y: from.offset.y + (destination.offset.y - from.offset.y) * ease), userAdjusted: destination.userAdjusted)
                if t == 1 { self.stop() }
            }
        }
    }
    func resumeAutoFit() { transform.userAdjusted = false }
    func stop() { timer?.invalidate(); timer = nil; zoomDestination = nil; generation = UUID() }
    deinit { timer?.invalidate() }
}

/// One event surface, independent of node count; no node is draggable.
struct LiveMapInput: NSViewRepresentable {
    var hit: (CGPoint) -> Bool
    var select: (CGPoint) -> Void
    var fit: () -> Void
    var pan: (CGSize) -> Void
    var zoom: (CGFloat, CGPoint) -> Void
    var coast: (CGSize) -> Void
    var key: (NSEvent) -> Bool
    var focusChanged: (Bool) -> Void = { _ in }
    func makeNSView(context: Context) -> InputView { let view = InputView(); updateNSView(view, context: context); return view }
    func updateNSView(_ view: InputView, context: Context) { view.input = self }
    final class InputView: NSView {
        var input: LiveMapInput?
        var last: CGPoint = .zero
        var began: CGPoint = .zero
        var canPan = false
        var dragged = false
        var lastTime: TimeInterval = 0
        var velocity: CGSize = .zero
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { input?.focusChanged(true) }
            return accepted
        }
        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted { input?.focusChanged(false) }
            return accepted
        }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            began = convert(event.locationInWindow, from: nil); last = began
            canPan = input?.hit(began) != true; dragged = false; velocity = .zero; lastTime = event.timestamp
            if event.clickCount == 2 && canPan { input?.fit(); canPan = false }
        }
        override func mouseDragged(with event: NSEvent) {
            guard canPan else { return }
            let point = convert(event.locationInWindow, from: nil)
            if !dragged && hypot(point.x - began.x, point.y - began.y) < 3 { return }
            LocalEvents.shared.record("map.pan", surface: "map", props: ["input": "drag"], sampleEvery: 1)
            dragged = true
            let delta = CGSize(width: point.x - last.x, height: point.y - last.y)
            let dt = max(1 / 120, event.timestamp - lastTime)
            velocity = CGSize(width: delta.width / dt, height: delta.height / dt)
            input?.pan(delta); last = point; lastTime = event.timestamp
        }
        override func mouseUp(with event: NSEvent) {
            if dragged { input?.coast(velocity) }
            else if event.clickCount == 1 { input?.select(convert(event.locationInWindow, from: nil)) }
        }
        override func scrollWheel(with event: NSEvent) {
            let pans = event.hasPreciseScrollingDeltas && event.modifierFlags.intersection([.command, .option]).isEmpty
            LocalEvents.shared.record("map.scroll", surface: "map", props: ["mode": pans ? "pan" : "zoom", "deltaX": event.scrollingDeltaX, "deltaY": event.scrollingDeltaY, "isDirectionInvertedFromDevice": event.isDirectionInvertedFromDevice, "hasPreciseScrollingDeltas": event.hasPreciseScrollingDeltas], sampleEvery: 1)
            if pans {
                // AppKit already applies the user's scroll preference. In this flipped
                // canvas (+y down), document displacement matches the delivered deltas,
                // just as in a flipped NSScrollView document. Momentum stays native.
                input?.pan(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
            } else {
                // Zoom follows the physical wheel: wheel up zooms in, as in Maps.
                // Only here do we need raw device direction, undoing AppKit's natural
                // scroll inversion. Never undo the user's preference for canvas pans.
                let deviceY = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1)
                input?.zoom(exp(deviceY * (event.hasPreciseScrollingDeltas ? 0.006 : 0.035)), convert(event.locationInWindow, from: nil))
            }
        }
        override func magnify(with event: NSEvent) {
            LocalEvents.shared.record("map.zoom", surface: "map", props: ["input": "pinch", "magnification": event.magnification], sampleEvery: 1)
            input?.zoom(1 + event.magnification, convert(event.locationInWindow, from: nil)) }
        override func keyDown(with event: NSEvent) { if input?.key(event) != true { super.keyDown(with: event) } }
    }
}
