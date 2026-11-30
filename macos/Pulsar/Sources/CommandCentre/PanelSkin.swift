import AppKit
import SwiftUI
import WebKit

enum PanelSkin {
    enum Panel: String {
        case slack, claude

        var defaultsKey: String { "commandCentre.restyle" + (self == .slack ? "Slack" : "Claude") }
        var host: String { self == .slack ? "app.slack.com" : "claude.ai" }
        var probes: [String] {
            switch self {
            // Selectors observed on the live client, 30 Nov 2026; the probe falls back if they change.
            case .slack: return [".p-client_workspace", ".p-tab_rail", ".p-view_contents--sidebar", ".p-view_contents--primary"]
            case .claude: return ["main", "header"]
            }
        }
    }

    enum Mode { case light, dark }
    enum Pane: String { case stock, conversation, sidebar }
    enum Event { case none, toggle, navigation, escape }

    static func compactPane(width: CGFloat, overlayOpen: Bool, event: Event = .none,
                            enabled: Bool = true, degraded: Bool = false) -> Pane {
        guard enabled, !degraded, width < 700 else { return .stock }
        switch event {
        case .navigation, .escape: return .conversation
        case .toggle: return overlayOpen ? .conversation : .sidebar
        case .none: return overlayOpen ? .sidebar : .conversation
        }
    }

    static func conversationID(_ url: URL?) -> String? {
        guard let url, url.scheme == "https", url.host == Panel.slack.host else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 3, parts[0] == "client", !parts[1].isEmpty,
              parts[2].first.map({ "CDG".contains($0) }) == true else { return nil }
        return parts[1] + "/" + parts[2]
    }

    static func cssVariables(_ values: [(String, String)]) -> String {
        values.map { "--pulsar-\($0.0): \($0.1);" }.joined(separator: "\n")
    }

    static func tokenVariables(mode: Mode) -> String {
        let appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)!
        var values: [(String, String)] = []
        appearance.performAsCurrentDrawingAppearance {
            for (name, token) in [("surface", DesignTokens.surface), ("raised", DesignTokens.raised),
                                  ("border", DesignTokens.border), ("text", DesignTokens.textPrimary),
                                  ("text-secondary", DesignTokens.textSecondary), ("text-tertiary", DesignTokens.textTertiary),
                                  ("accent", DesignTokens.accent), ("success", DesignTokens.success),
                                  ("warning", DesignTokens.warning), ("danger", DesignTokens.danger)] {
                let color = NSColor(token).usingColorSpace(.sRGB)!
                values.append((name, String(format: "rgba(%d, %d, %d, %.3f)",
                    Int((color.redComponent * 255).rounded()), Int((color.greenComponent * 255).rounded()),
                    Int((color.blueComponent * 255).rounded()), Double(color.alphaComponent))))
            }
        }
        values.append(("radius", "\(Int(DesignTokens.Radius.medium))px"))
        return cssVariables(values)
    }

    // Native content uses registered Inter/Bricolage/JetBrains. Embedded service content
    // and controls use the service-safe system stack, preserving code/semantic typefaces.
    // See design/spec/HARDENING-R2-IMPLEMENTATION.md for the amended typography boundary.
    static func stylesheet(panel: Panel, probesPassed: Bool) -> String {
        let scope = "html[data-pulsar-panel=\"\(panel.rawValue)\"]"
        let base = """
        \(scope) { \(tokenVariables(mode: .light)) }
        @media (prefers-color-scheme: dark) { \(scope) { \(tokenVariables(mode: .dark)) } }
        \(scope) body, \(scope) button, \(scope) input, \(scope) textarea, \(scope) select {
            font-family: -apple-system, BlinkMacSystemFont, system-ui, sans-serif !important;
        }
        \(scope) * { scrollbar-color: var(--pulsar-border) transparent; scrollbar-width: thin; }
        \(scope) ::-webkit-scrollbar { width: 8px; height: 8px; }
        \(scope) ::-webkit-scrollbar-thumb { background: var(--pulsar-border); border-radius: var(--pulsar-radius); }
        \(scope) ::-webkit-scrollbar-track { background: transparent; }
        """
        guard probesPassed else { return base }
        let surfaces = panel == .slack
            // Not the rail or sidebar: Slack themes them light-on-dark, so a Pulsar surface there hides the text.
            ? [".p-view_contents--primary"]
            : ["main", "header"]
        let selectors = surfaces.map { "\(scope) \($0)" }.joined(separator: ", ")
        let site = """
        \(scope), \(scope) body { margin: 0 !important; padding: 0 !important; background: var(--pulsar-surface) !important; }
        \(selectors) { background-color: var(--pulsar-surface) !important; border-color: var(--pulsar-border) !important; }
        \(scope) \(panel == .slack ? ".p-client_workspace" : "main") {
            border: 0 !important; border-radius: 0 !important; box-shadow: none !important;
        }
        \(scope) [data-pulsar-chrome] { display: none !important; }
        \(scope) textarea, \(scope) [contenteditable=true] { border-color: var(--pulsar-border) !important; border-radius: var(--pulsar-radius) !important; }
        """
        guard panel == .slack else { return base + "\n" + site }
        // Slack's top bar sits on its purple theme; give it Pulsar's surface so it reads as
        // one header with Pulsar's strip. Search keeps a visible field and outline.
        let topBar = """
        \(scope) .p-ia4_top_nav { background: var(--pulsar-surface) !important; color: var(--pulsar-text) !important; border-bottom: 1px solid var(--pulsar-border) !important; }
        \(scope) .p-ia4_top_nav button, \(scope) .p-ia4_top_nav svg { color: var(--pulsar-text-secondary) !important; }
        \(scope) .p-top_nav__search__container { background: var(--pulsar-raised) !important; color: var(--pulsar-text-secondary) !important; box-shadow: inset 0 0 0 1px var(--pulsar-border) !important; border-radius: var(--pulsar-radius) !important; }
        \(scope) .p-top_nav__search__container * { color: inherit !important; }
        """
        // Native panel points govern compact mode; pageZoom makes CSS viewport width unsuitable.
        let compact = "\(scope)[data-pulsar-pane=conversation], \(scope)[data-pulsar-pane=sidebar]"
        let compactRules = ["conversation", "sidebar"].map { pane in
            let root = "\(scope)[data-pulsar-pane=\(pane)]"
            return """
            \(root) .p-view_contents--primary { position: fixed !important; top: var(--pulsar-content-top) !important; bottom: 0 !important; left: 0 !important; right: 0 !important; width: 100% !important; height: auto !important; min-width: 0 !important; z-index: 1 !important; }
            \(root) .p-view_contents--sidebar { display: \(pane == "sidebar" ? "flex" : "none") !important; position: fixed !important; top: var(--pulsar-content-top) !important; bottom: 0 !important; left: 0 !important; right: 0 !important; width: auto !important; max-width: none !important; min-width: 0 !important; z-index: 10002 !important; background: var(--pulsar-slack-sidebar, transparent) !important; opacity: 1 !important; }
            \(root) .p-tab_rail, \(root) .p-tab_rail * { display: none !important; visibility: hidden !important; }
            \(root) .p-control_strip { display: \(pane == "sidebar" ? "flex" : "none") !important; z-index: 10003 !important; }
            """
        }.joined(separator: "\n")
        return base + "\n" + site + "\n" + topBar + "\n\(compact) { overflow: hidden; }\n" + compactRules
    }

    static func script(panel: Panel, enabled: Bool, pane: Pane, probes: [String]? = nil) -> String {
        func json<T: Encodable>(_ value: T) -> String { String(data: try! JSONEncoder().encode(value), encoding: .utf8)! }
        return """
        /* pulsar-skin */
        (() => {
            if (location.protocol !== 'https:' || location.hostname !== \(json(panel.host))) return;
            const root = document.documentElement;
            const probes = \(json(probes ?? panel.probes));
            const safeCSS = \(json(stylesheet(panel: panel, probesPassed: false)));
            const siteCSS = \(json(stylesheet(panel: panel, probesPassed: true)));
            let enabled = \(enabled), pane = \(json(pane.rawValue)), lastDegraded, lastProbedPane = null, lastProbeAt = 0;
            const report = value => window.webkit.messageHandlers.pulsarSkin.postMessage(value);
            const hiddenControls = new Map();
            const restoreControls = () => {
                for (const [el, previous] of hiddenControls) {
                    if (previous.value) el.style.setProperty('visibility', previous.value, previous.priority);
                    else el.style.removeProperty('visibility');
                }
                hiddenControls.clear();
            };
            const hideOverlappingControls = () => {
                restoreControls();
                const composer = document.querySelector('.workspace__primary_view_footer [class*="messageInput"], .p-message_pane_input [role="textbox"], [data-qa="message_input"]');
                const box = composer?.getBoundingClientRect();
                const client = document.querySelector('.p-client_workspace')?.getBoundingClientRect();
                const popup = '[role="dialog"], [role="menu"], [role="listbox"], [role="tooltip"], .c-popover';
                const intersects = (a, b) => a.width > 0 && a.height > 0 && b.width > 0 && b.height > 0 &&
                    a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;
                // Rail controls stay hidden; anything else sitting on top of the composer is found
                // by sampling points over it (cheap, and catches static children of positioned parents).
                for (const el of document.querySelectorAll('.p-tab_rail')) {
                    hiddenControls.set(el, {value: el.style.getPropertyValue('visibility'), priority: el.style.getPropertyPriority('visibility')});
                    el.style.setProperty('visibility', 'hidden', 'important');
                }
                let overlaps = 0;
                const area = composer?.closest('.workspace__primary_view_footer, .p-message_pane_input') || composer;
                const zone = area?.getBoundingClientRect();
                if (zone && zone.width > 0 && zone.height > 0) {
                    const seen = new Set();
                    for (let i = 0; i < 6; i++) for (let j = 0; j < 3; j++) {
                        const x = zone.left + 6 + (zone.width - 12) * i / 5, y = zone.top + 4 + (zone.height - 8) * j / 2;
                        const top = document.elementFromPoint(x, y);
                        if (!top || area.contains(top) || top.closest(popup)) continue;
                        let target = top;
                        for (let el = top; el && el !== document.body; el = el.parentElement) {
                            if (el.contains(area)) break;
                            const pos = getComputedStyle(el).position;
                            if (pos === 'fixed' || pos === 'absolute' || pos === 'sticky') { target = el; break; }
                        }
                        if (target.contains(area) || seen.has(target)) continue;
                        seen.add(target); overlaps++;
                        hiddenControls.set(target, {value: target.style.getPropertyValue('visibility'), priority: target.style.getPropertyPriority('visibility')});
                        target.style.setProperty('visibility', 'hidden', 'important');
                    }
                }
                console.log('[Pulsar] slack hid ' + overlaps + ' overlapping controls');
                report({overlappingControls: overlaps});
            };
            const apply = () => {
                if (!enabled) {
                    restoreControls();
                    document.getElementById('pulsar-skin')?.remove();
                    root.removeAttribute('data-pulsar-panel'); root.removeAttribute('data-pulsar-pane');
                    return;
                }
                let degraded = !probes.every(selector => document.querySelector(selector));
                const workspace = document.querySelector('.p-client_workspace');
                if (workspace) root.style.setProperty('--pulsar-content-top', Math.max(0, workspace.getBoundingClientRect().top) + 'px');
                const themeBg = document.querySelector('.p-theme_background');
                // Slack paints its theme as a background image, so its colour is often transparent:
                // take the image's first colour stop, else the top bar's colour, else a dark neutral.
                const opaque = c => c && !/rgba\\([^)]*,\\s*0\\)/.test(c) && c !== 'transparent';
                let sidebarBg = null;
                if (themeBg) {
                    const cs = getComputedStyle(themeBg);
                    sidebarBg = opaque(cs.backgroundColor) ? cs.backgroundColor : ((cs.backgroundImage.match(/rgba?\\([^)]*\\)/) || [])[0] || null);
                }
                if (!opaque(sidebarBg)) {
                    for (let el = document.elementFromPoint(innerWidth / 2, 8); el; el = el.parentElement) {
                        const c = getComputedStyle(el).backgroundColor; if (opaque(c)) { sidebarBg = c; break; }
                    }
                }
                root.style.setProperty('--pulsar-slack-sidebar', opaque(sidebarBg) ? sidebarBg : 'rgb(26, 29, 33)');
                root.setAttribute('data-pulsar-panel', \(json(panel.rawValue)));
                root.setAttribute('data-pulsar-pane', degraded ? 'stock' : pane);
                // Only noninteractive branding leaves may disappear; header controls stay reachable.
                const chromeSelector = \(json(panel == .slack ? ".p-top_nav .p-top_nav__workspace_name" : "header [data-testid='claude-logo']"));
                document.querySelectorAll('[data-pulsar-chrome], ' + chromeSelector).forEach(node => {
                    const interactive = 'a,button,input,textarea,select,label,summary,[role],[tabindex],[contenteditable]';
                    if (node.matches(chromeSelector) && !node.closest(interactive) && !node.querySelector(interactive) && !node.children.length)
                        node.setAttribute('data-pulsar-chrome', '');
                    else node.removeAttribute('data-pulsar-chrome');
                });
                let style = document.getElementById('pulsar-skin');
                if (!style) { style = document.createElement('style'); style.id = 'pulsar-skin'; (document.head || root).appendChild(style); }
                const css = degraded ? safeCSS : siteCSS;
                if (style.textContent !== css) style.textContent = css;
                // Legibility probe: if sidebar text falls below WCAG AA (4.5:1) against what is
                // actually behind it, drop to Slack's stock layout rather than show unreadable text.
                const probeNow = Date.now();
                if (!degraded && \(panel == .slack ? "true" : "false") && (pane !== lastProbedPane || probeNow - lastProbeAt > 10000)) {
                    lastProbedPane = pane; lastProbeAt = probeNow;
                    const lum = c => { const m = c.match(/[\\d.]+/g); if (!m) return null;
                        const [r, g, b] = m.slice(0, 3).map(v => { v = v / 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); });
                        return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
                    const bgOf = el => { for (; el && !el.classList.contains('p-client_workspace'); el = el.parentElement) { const c = getComputedStyle(el).backgroundColor;
                        const a = (c.match(/[\\d.]+/g) || [])[3]; if (c && c !== 'transparent' && (a === undefined || +a > 0.5)) return c; } return null; };
                    const name = document.querySelector('.p-view_contents--sidebar .p-channel_sidebar__name, .p-view_contents--sidebar [data-qa="channel_sidebar_name"]');
                    if (name && name.getClientRects().length) {
                        const fg = lum(getComputedStyle(name).color), bg = lum(bgOf(name) || root.style.getPropertyValue('--pulsar-slack-sidebar') || 'rgb(255,255,255)');
                        if (fg !== null && bg !== null) {
                            const ratio = (Math.max(fg, bg) + 0.05) / (Math.min(fg, bg) + 0.05);
                            if (ratio < 4.5) { degraded = true; root.setAttribute('data-pulsar-pane', 'stock'); style.textContent = safeCSS; }
                        }
                    }
                }
                if (\(panel == .slack ? "true" : "false") && !degraded && pane !== 'stock') hideOverlappingControls();
                else restoreControls();
                if (lastDegraded !== degraded) { lastDegraded = degraded; report({skinDegraded: degraded, missing: probes.filter(selector => !document.querySelector(selector))}); }
            };
            const diagOn = \(ProcessInfo.processInfo.environment["PULSAR_SKIN_DIAG"] == "1");
            const diagSidebar = () => {
                // Dev-only: computed layout of the Slack sidebar and its ancestors. Never text.
                const out = [];
                for (let el = document.querySelector('.p-view_contents--sidebar'); el && el !== document.body; el = el.parentElement) {
                    const cs = getComputedStyle(el), r = el.getBoundingClientRect();
                    out.push(el.tagName.toLowerCase() + '.' + (typeof el.className === 'string' ? el.className.trim().split(/\\s+/).slice(0, 2).join('.') : '') +
                        ' d=' + cs.display + ' p=' + cs.position + ' tf=' + cs.transform + ' ct=' + cs.contain + ' ov=' + cs.overflow +
                        ' vis=' + cs.visibility + ' op=' + cs.opacity + ' z=' + cs.zIndex + ' bg=' + cs.backgroundColor +
                        ' ' + Math.round(r.left) + ',' + Math.round(r.top) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height));
                }
                for (let el = document.elementFromPoint(innerWidth / 2, 20); el && el !== document.body; el = el.parentElement) {
                    const cs = getComputedStyle(el), r = el.getBoundingClientRect();
                    out.push('top: ' + el.tagName.toLowerCase() + '.' + (typeof el.className === 'string' ? el.className.trim().split(/\\s+/).slice(0, 3).join('.') : '') +
                        ' bg=' + cs.backgroundColor + ' img=' + (cs.backgroundImage === 'none' ? '-' : 'yes') + ' color=' + cs.color + ' ' + Math.round(r.top) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height));
                }
                report({diag: out});
            };
            window.__pulsarSkinUpdate = (nextEnabled, nextPane) => {
                enabled = nextEnabled; pane = nextPane; apply();
                if (diagOn) setTimeout(diagSidebar, 500);
            };
            // Streaming chat and Slack's live UI mutate the DOM constantly; re-applying on
            // every frame made both panels sluggish. A trailing debounce on structure only.
            let timer = null;
            new MutationObserver(() => {
                if (timer) clearTimeout(timer);
                timer = setTimeout(() => { timer = null; apply(); }, 600);
            }).observe(root, {childList: true, subtree: true});
            window.addEventListener('resize', apply);
            const colorScheme = matchMedia('(prefers-color-scheme: dark)');
            let lastAppearance;
            const appearanceChanged = () => {
                const appearance = colorScheme.matches ? 'dark' : 'light';
                if (appearance === lastAppearance) return;
                lastAppearance = appearance;
                // Invalidate the contrast probe's throttle, and sample Slack's current
                // sidebar colour again after the page's media styles have settled.
                requestAnimationFrame(() => {
                    lastProbedPane = null; lastProbeAt = 0;
                    apply();
                    report({appearance: appearance});
                });
            };
            colorScheme.addEventListener('change', appearanceChanged);
            document.addEventListener('keydown', event => {
                if (event.key === 'Escape' && enabled && pane === 'sidebar') report({escape: true});
            }, true);
            apply();
            appearanceChanged();
            if (\(ProcessInfo.processInfo.environment["PULSAR_SKIN_DIAG"] == "1")) setTimeout(() => {
                // Dev-only: layout structure (tag, id, role, testid, classes) of large boxes. Never text.
                const vw = innerWidth * innerHeight, out = [];
                const walk = (el, depth) => {
                    if (depth > 22 || out.length > 160) return;
                    const r = el.getBoundingClientRect();
                    if (r.width * r.height > vw * 0.15 || (r.left < 4 && r.width < 90 && r.height > innerHeight * 0.5)) {
                        out.push(depth + ' ' + el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') +
                            (el.getAttribute('role') ? '[role=' + el.getAttribute('role') + ']' : '') +
                            (el.dataset.testid ? '[testid=' + el.dataset.testid + ']' : '') +
                            (typeof el.className === 'string' && el.className ? '.' + el.className.trim().split(/\\s+/).slice(0, 4).join('.') : '') +
                            ' ' + Math.round(r.left) + ',' + Math.round(r.top) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height));
                    }
                    for (const c of el.children) walk(c, depth + 1);
                };
                walk(document.body, 0);
                // Bottom strip of the conversation: what sits where the composer is (class names only).
                const primary = document.querySelector('.p-view_contents--primary')?.getBoundingClientRect();
                if (primary) for (const fx of [0.04, 0.12, 0.5, 0.9]) {
                    const x = primary.left + primary.width * fx, y = primary.bottom - 40;
                    const chain = [];
                    for (let el = document.elementFromPoint(x, y); el && el !== document.body && chain.length < 9; el = el.parentElement) {
                        chain.push(el.tagName.toLowerCase() + (el.getAttribute('role') ? '[role=' + el.getAttribute('role') + ']' : '') +
                            (el.dataset.qa ? '[qa=' + el.dataset.qa + ']' : '') +
                            (typeof el.className === 'string' && el.className ? '.' + el.className.trim().split(/\\s+/).slice(0, 2).join('.') : '') +
                            '{' + getComputedStyle(el).position + '}');
                    }
                    out.push('bottom@' + fx + ': ' + chain.join(' < '));
                }
                report({diag: out});
            }, 20000);
        })();
        """
    }
}

@MainActor
final class PanelSkinController: NSObject, ObservableObject, WKScriptMessageHandler {
    let panel: PanelSkin.Panel
    @Published private(set) var skinDegraded = true
    @Published private(set) var pane: PanelSkin.Pane = .stock
    private weak var webView: WKWebView?
    private var defaultsObservation: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?
    private var width: CGFloat = 1000
    private var lastConversation: String?
    private var enabled: Bool { UserDefaults.standard.object(forKey: panel.defaultsKey) as? Bool ?? true }

    init(panel: PanelSkin.Panel) {
        self.panel = panel
        super.init()
        defaultsObservation = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.update() }
            }
    }

    deinit { if let defaultsObservation { NotificationCenter.default.removeObserver(defaultsObservation) } }

    func install(in configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(WeakSkinHandler(self), name: "pulsarSkin")
        configuration.userContentController.addUserScript(WKUserScript(source: PanelSkin.script(panel: panel, enabled: enabled, pane: pane),
            injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    func attach(_ webView: WKWebView) {
        self.webView = webView
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = NSColor(DesignTokens.surface)
        // Both web panels follow the app, including explicit app overrides. WebKit
        // propagates this to prefers-color-scheme without navigating or reloading.
        webView.appearance = NSApp.effectiveAppearance
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.webView?.appearance = NSApp.effectiveAppearance
            }
        }
    }

    func resize(_ width: CGFloat) { self.width = width; update() }
    func toggle() { update(event: .toggle) }
    func closeSidebar() { update(event: .escape) }
    func navigated(to url: URL?) {
        let next = PanelSkin.conversationID(url)
        defer { lastConversation = next }
        if let next, next != lastConversation { update(event: .navigation) }
    }

    private func update(event: PanelSkin.Event = .none) {
        let next = panel == .slack ? PanelSkin.compactPane(width: width, overlayOpen: pane == .sidebar,
            event: event, enabled: enabled, degraded: skinDegraded) : .stock
        if pane != next { pane = next }
        guard let webView else { return }
        let content = webView.configuration.userContentController
        let others = content.userScripts.filter { !$0.source.hasPrefix("/* pulsar-skin */") }
        content.removeAllUserScripts()
        others.forEach { content.addUserScript($0) }
        content.addUserScript(WKUserScript(source: PanelSkin.script(panel: panel, enabled: enabled, pane: pane),
            injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView.evaluateJavaScript("window.__pulsarSkinUpdate?.(\(enabled), '\(pane.rawValue)')", completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https", message.frameInfo.securityOrigin.host == panel.host,
              let body = message.body as? [String: Any] else { return }
        if let degraded = body["skinDegraded"] as? Bool {
            skinDegraded = degraded
            // Selector names only, never page text: lets a site layout change be diagnosed.
            let missing = (body["missing"] as? [String] ?? []).joined(separator: " ")
            NSLog("[Pulsar] %@ skin %@%@", panel.rawValue, degraded ? "degraded; base styles only" : "applied",
                  missing.isEmpty ? "" : " (missing: \(missing))")
            update()
        }
        if let count = body["overlappingControls"] as? Int {
            NSLog("[Pulsar] slack hid %d overlapping controls", count)
        }
        if let diag = body["diag"] as? [String] { NSLog("[Pulsar] %@ skin diag\n%@", panel.rawValue, diag.joined(separator: "\n")) }
        if let appearance = body["appearance"] as? String, ["light", "dark"].contains(appearance) {
            NSLog("[Pulsar] %@ page appearance %@", panel.rawValue, appearance)
        }
        if body["escape"] as? Bool == true { update(event: .escape) }
    }
}

@MainActor
private final class WeakSkinHandler: NSObject, WKScriptMessageHandler {
    weak var target: PanelSkinController?
    init(_ target: PanelSkinController) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
