import SwiftUI

/// When a module shows its loader, its content or its error, from the moment it started
/// waiting for its first real data. Pure, so the timing is tested without a clock.
enum ModuleLoadPolicy {
    /// Data that arrives this fast never shows a loader.
    static let delay: TimeInterval = 0.15
    /// A loader that has appeared stays at least this long, so it never flickers.
    static let minimumShown: TimeInterval = 0.3
    static let timeout: TimeInterval = 20

    enum Display: Equatable { case nothing, loader, content, timedOut }

    static func display(started: Date, readyAt: Date?, now: Date, timeout: TimeInterval = timeout) -> Display {
        let shownAt = started.addingTimeInterval(delay)
        if let readyAt {
            if readyAt < shownAt { return .content }
            return now >= max(readyAt, shownAt.addingTimeInterval(minimumShown)) ? .content : .loader
        }
        if now.timeIntervalSince(started) >= timeout { return .timedOut }
        return now < shownAt ? .nothing : .loader
    }

    /// The only moments the display can change, so the view redraws then and never polls.
    static func changes(started: Date, readyAt: Date?, timeout: TimeInterval = timeout) -> [Date] {
        let shownAt = started.addingTimeInterval(delay)
        if let readyAt { return readyAt < shownAt ? [] : [max(readyAt, shownAt.addingTimeInterval(minimumShown))] }
        return [shownAt, started.addingTimeInterval(timeout)]
    }
}

/// The one loading look for every module: a dot circling a quiet ring, and a short line
/// saying what it is fetching. Still under Reduce Motion.
struct ModuleLoader: View {
    let fetching: String
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false
    private var size: CGFloat { compact ? 12 : 22 }

    var body: some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: DesignTokens.Space.xs)) : AnyLayout(VStackLayout(spacing: DesignTokens.Space.sm))
        layout {
            ZStack {
                Circle().strokeBorder(DesignTokens.border, lineWidth: 1.5)
                Circle().fill(DesignTokens.accent).frame(width: size * 0.3, height: size * 0.3)
                    .offset(y: -size / 2 + size * 0.15)
                    .rotationEffect(.degrees(turning ? 360 : 0))
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            Text(fetching).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                .lineLimit(compact ? 1 : 2).multilineTextAlignment(.center)
        }
        .padding(compact ? 0 : DesignTokens.Space.lg)
        .frame(maxWidth: compact ? nil : .infinity, maxHeight: compact ? nil : .infinity)
        // Full-size loaders cover whatever sits under them, such as a blank web page.
        .background(compact ? Color.clear : DesignTokens.surface)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(fetching)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { turning = true }
        }
    }
}

/// Shows `content` once its first real data is in. Until then: nothing for 150 ms, then the
/// loader for at least 300 ms; after `timeout`, the plain error `timedOut`. A `failure`
/// reported before the data arrives shows straight away. Once shown, the content stays.
///
///     ModuleLoadingGate(ready: store.loaded, fetching: "Reading the work log…",
///                       timedOut: "The work log didn’t load.", retry: store.reload) { list }
struct ModuleLoadingGate<Content: View>: View {
    let ready: Bool
    let fetching: String
    let timedOut: String
    var failure: String?
    var timeout: TimeInterval = ModuleLoadPolicy.timeout
    var compact = false
    var retry: (() -> Void)?
    @ViewBuilder let content: () -> Content
    @State private var started = Date()
    @State private var readyAt: Date?
    @State private var now = Date()

    init(ready: Bool, fetching: String, timedOut: String, failure: String? = nil,
         timeout: TimeInterval = ModuleLoadPolicy.timeout, compact: Bool = false,
         retry: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.ready = ready; self.fetching = fetching; self.timedOut = timedOut; self.failure = failure
        self.timeout = timeout; self.compact = compact; self.retry = retry; self.content = content
    }

    var body: some View {
        Group {
            switch display(now) {
            case .content: content()
            case .loader: ModuleLoader(fetching: fetching, compact: compact)
            case .nothing: Color.clear.accessibilityHidden(true)
            case .timedOut: problem(timedOut)
            }
        }
        .onChange(of: ready, initial: true) { _, ready in
            if ready, readyAt == nil { readyAt = Date() }
        }
        // Wake only at the moments the display can change; no polling.
        .task(id: ChangeKey(started: started, readyAt: readyAt)) {
            for date in ModuleLoadPolicy.changes(started: started, readyAt: readyAt, timeout: timeout) {
                let wait = date.timeIntervalSinceNow
                if wait > 0 { try? await SafeSleep.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                guard !Task.isCancelled else { return }
                now = Date()
            }
        }
    }
    private struct ChangeKey: Equatable { let started: Date; let readyAt: Date? }

    private func display(_ now: Date) -> ModuleLoadPolicy.Display {
        // Data already in on first draw is shown at once, before onChange records it.
        if ready && readyAt == nil { return .content }
        if readyAt == nil, failure != nil { return .timedOut }
        return ModuleLoadPolicy.display(started: started, readyAt: readyAt, now: now, timeout: timeout)
    }

    @ViewBuilder private func problem(_ fallback: String) -> some View {
        let text = failure ?? fallback
        if compact {
            Text(text).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
        } else if let retry {
            ErrorState(text: text) { started = Date(); now = started; retry() }
        } else {
            Text(text).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary)
                .padding(DesignTokens.Space.twenty)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DesignTokens.surface)
        }
    }
}
