import AppKit
import WebKit

// Failure before a click differs from a click whose delivery could not be proved.
enum MissionRemoteResult: Equatable, Sendable {
    case confirmed
    case notSent(String)
    case unconfirmed(String)
}

/// Versioned, deliberately narrow DOM adapters. Unknown layouts never get an Enter fallback,
/// broad text search, or a click outside the single recognized composer. These signatures
/// mirror the semantic editor/message attributes used by the existing web composer.
enum MissionRemoteComposer {
    static let adapterVersion = 1
    private static func shape(url: URL) -> String {
        """
        if (location.href !== \(OrchestratorComposer.encoded(url.absoluteString))) return 'navigated';
        const version = \(adapterVersion);
        const text = e => (e.value ?? e.innerText ?? '').replace(/\\r\\n/g, '\\n').trimEnd();
        const visible = e => !!e.getClientRects().length && !e.closest('[hidden], [aria-hidden="true"]');
        const mains = [...document.querySelectorAll('main')].filter(visible);
        if (mains.length !== 1) return 'unknown';
        const main = mains[0];
        const editors = [...main.querySelectorAll('[contenteditable="true"][role="textbox"], textarea')].filter(visible);
        if (editors.length !== 1) return 'unknown';
        const editor = editors[0];
        const rich = editor.matches('.ProseMirror[contenteditable="true"][role="textbox"]');
        const plain = editor.matches('textarea') && /^(message|reply)/i.test(editor.getAttribute('placeholder') || editor.getAttribute('aria-label') || '');
        if (!rich && !plain) return 'unknown';
        const scope = editor.closest('form, [data-testid="chat-input"], [data-testid="composer"]');
        if (!scope || !main.contains(scope)) return 'unknown';
        const buttons = [...scope.querySelectorAll('button')].filter(b => visible(b) &&
            /^(send|send message|send prompt)$/i.test(b.getAttribute('aria-label') || ''));
        if (buttons.length !== 1) return 'unknown';
        const button = buttons[0];
        const messages = () => [...main.querySelectorAll('[data-testid="user-message"], [data-message-author-role="user"], [data-is-user-message="true"]')]
            .filter(e => !e.isContentEditable && !e.closest('[contenteditable="true"]'));
        """
    }
    static func insert(_ payload: String, url: URL) -> String {
        """
        (() => { \(shape(url: url))
            if (editor.disabled || editor.readOnly || editor.getAttribute('aria-disabled') === 'true') return 'unavailable';
            if (text(editor).trim()) return 'occupied';
            const payload = \(OrchestratorComposer.encoded(payload));
            window.__pulsarMission = {version, editor, button, scope, payload, before: new Set(messages()), beforeCount: messages().filter(e => text(e) === payload.trimEnd()).length, clicked: false};
            editor.focus();
            if (editor.tagName === 'TEXTAREA') {
                Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(editor, payload);
            } else if (!document.execCommand('insertText', false, payload)) return 'insertion-failed';
            editor.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: payload}));
            return text(editor) === payload.trimEnd() ? 'inserted' : 'insertion-failed';
        })()
        """
    }
    static func submit(_ payload: String, url: URL) -> String {
        """
        (() => { \(shape(url: url))
            const state = window.__pulsarMission;
            if (!state || state.version !== version || state.editor !== editor || state.button !== button || state.scope !== scope || state.clicked ||
                state.payload !== \(OrchestratorComposer.encoded(payload)) || text(editor) !== state.payload.trimEnd()) return 'changed';
            if (button.disabled || button.getAttribute('aria-disabled') === 'true') return 'disabled';
            state.clicked = true; button.click(); return 'submitted';
        })()
        """
    }
    static func confirmation(_ payload: String, url: URL) -> String {
        """
        (() => { \(shape(url: url))
            const state = window.__pulsarMission;
            if (!state || state.version !== version || !state.clicked || state.payload !== \(OrchestratorComposer.encoded(payload))) return false;
            return !text(editor).trim() && messages().filter(e => text(e) === state.payload.trimEnd()).length > state.beforeCount
                && messages().some(e => !state.before.has(e) && text(e) === state.payload.trimEnd());
        })()
        """
    }
    /// Only undo our exact draft, in this isolated page. Never clear a pre-existing/changed draft.
    static func rollback(_ payload: String, url: URL) -> String {
        """
        (() => { \(shape(url: url))
            const state = window.__pulsarMission;
            if (!state || state.clicked || state.editor !== editor || text(editor) !== \(OrchestratorComposer.encoded(payload)).trimEnd()) return false;
            editor.focus();
            if (editor.tagName === 'TEXTAREA') Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(editor, '');
            else { const range = document.createRange(); range.selectNodeContents(editor);
                const selection = window.getSelection(); selection.removeAllRanges(); selection.addRange(range); document.execCommand('delete'); }
            editor.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'deleteContentBackward'}));
            return true;
        })()
        """
    }

    @MainActor static func deliver(_ payload: String, in web: WKWebView, url: URL,
                                    timeout: TimeInterval = 20) async -> MissionRemoteResult {
        await deliver(payload, url: url, timeout: timeout, loading: { web.isLoading }, evaluate: { try await web.evaluateJavaScript($0) })
    }

    /// Evaluator seam also lets the offline DOM contract run without a WebKit helper service.
    @MainActor static func deliver(_ payload: String, url: URL, timeout: TimeInterval,
                                    loading: () -> Bool, evaluate: (String) async throws -> Any?) async -> MissionRemoteResult {
        var clicked = false
        var dispatchAttempted = false
        do {
            let deadline = Date().addingTimeInterval(timeout)
            var inserted = false
            while Date() < deadline {
                try Task.checkCancellation()
                if loading() { try await SafeSleep.sleep(.milliseconds(100)); continue }
                let result = try await evaluate(insert(payload, url: url)) as? String
                if result == "inserted" { inserted = true; break }
                if result == "occupied" { return .notSent("The session has a draft. Copy answer; its draft was left untouched.") }
                if result != "unknown" {
                    _ = try? await evaluate(rollback(payload, url: url))
                    return .notSent("Remote Control composer unavailable. Copy answer to send it.")
                }
                try await SafeSleep.sleep(.milliseconds(100))
            }
            guard inserted else { return .notSent("Remote Control page layout is unsupported or not ready. Copy answer to send it.") }
            while Date() < deadline {
                try Task.checkCancellation()
                dispatchAttempted = true
                let result = try await evaluate(submit(payload, url: url)) as? String
                if result == "submitted" { clicked = true; break }
                if result != "disabled" { break }
                try await SafeSleep.sleep(.milliseconds(100))
            }
            guard clicked else {
                _ = try? await evaluate(rollback(payload, url: url))
                return .notSent("Remote Control composer changed or Send is unavailable. Copy answer to send it.")
            }
            let confirmationDeadline = Date().addingTimeInterval(timeout)
            while Date() < confirmationDeadline {
                try Task.checkCancellation()
                if (try await evaluate(confirmation(payload, url: url))) as? Bool == true { return .confirmed }
                try await SafeSleep.sleep(.milliseconds(100))
            }
        } catch {
            // JS evaluation may fail after a click ran. Treat dispatch errors as ambiguous.
            if !clicked { _ = try? await evaluate(rollback(payload, url: url)) }
            return dispatchAttempted
                ? .unconfirmed("Delivery could not be confirmed. Check before copying; automatic retry is disabled.")
                : .notSent("Remote Control composer unavailable. Copy answer to send it.")
        }
        return .unconfirmed("Send was tapped, but the user turn was not confirmed. Check before copying; automatic retry is disabled.")
    }
}

@MainActor
enum MissionRemoteDelivery {
    static func send(_ authorization: MissionRemoteSend) async -> MissionRemoteResult {
        guard !UISnapshotMode.enabled, authorization.url.scheme == "https", authorization.url.host == "claude.ai",
              authorization.url.path.range(of: #"\A/code/session_[A-Za-z0-9]{1,128}\z"#, options: .regularExpression) != nil,
              authorization.url.query == nil, authorization.url.fragment == nil else {
            return .notSent("Remote Control link unavailable. Copy answer to send it.")
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = ChiefOfStaffWebModel.persistentWebsiteDataStore(account: authorization.account)
        configuration.preferences.inactiveSchedulingPolicy = .none
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: configuration)
        WebAccountEvents.observe(configuration.websiteDataStore, surface: "chat", storeID: ChiefOfStaffWebModel.websiteDataStoreIdentifier(account: authorization.account).uuidString, webView: web)
        let navigation = MissionRemoteNavigation(url: authorization.url)
        web.navigationDelegate = navigation; web.uiDelegate = navigation
        web.customUserAgent = ChiefOfStaffWebModel.userAgent
        // Attached but never activated, visible on a display, or made key. No main panel state changes.
        let window = MissionRemoteWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web; window.orderBack(nil)
        defer {
            // Both WebKit delegates are weak. Keep the URL/UI policy alive across the await,
            // including in optimized builds, until the isolated page has stopped loading.
            withExtendedLifetime(navigation) {
                web.stopLoading(); web.navigationDelegate = nil; web.uiDelegate = nil
                window.orderOut(nil); window.contentView = nil; window.close()
            }
        }
        web.load(URLRequest(url: authorization.url))
        return await MissionRemoteComposer.deliver(authorization.message, in: web, url: authorization.url)
    }
}

/// A login redirect, popup, or another conversation cannot become a send destination.
@MainActor
private final class MissionRemoteNavigation: NSObject, WKNavigationDelegate, WKUIDelegate {
    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }
    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoMasterKey.key())
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) { completionHandler() }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) { completionHandler(nil) }
    let url: URL
    init(url: URL) { self.url = url }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "missions")
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "missions")
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(WebDownloads.wantsDownload(response) ? .download : .allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if WebDownloads.wantsDownload(action) { return decisionHandler(.download) }
        decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == url ? .allow : .cancel)
    }
}

@MainActor
private final class MissionRemoteWindow: NSWindow {
    private static let origin = NSPoint(x: -40_000, y: -40_000)
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: NSRect(origin: Self.origin, size: contentRect.size), styleMask: styleMask, backing: backing, defer: flag)
        alphaValue = 0; ignoresMouseEvents = true; hasShadow = false; isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { NSRect(origin: Self.origin, size: frameRect.size) }
    override func setFrame(_ frameRect: NSRect, display flag: Bool) { super.setFrame(NSRect(origin: Self.origin, size: frameRect.size), display: flag) }
    override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(Self.origin) }
}
