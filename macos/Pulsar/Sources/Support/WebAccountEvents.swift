import WebKit

/// One observer per persistent web store, including named account stores used by
/// remote delivery. Only cookie presence and a dedicated email element are read.
@MainActor final class WebAccountEvents: NSObject, WKHTTPCookieStoreObserver {
    private static var observers: [String: WebAccountEvents] = [:]
    private let store: WKWebsiteDataStore
    private let surface: String
    private let storeID: String
    private weak var webView: WKWebView?
    private var signedIn = false
    private var email: String?
    private var generation = 0
    private var transition = 0
    static func observe(_ store: WKWebsiteDataStore, surface: String, storeID: String, webView: WKWebView? = nil) {
        guard !UISnapshotMode.enabled else { return }
        if let observer = observers[storeID] {
            if let webView { observer.webView = webView }
            return
        }
        let observer = WebAccountEvents(store: store, surface: surface, storeID: storeID, webView: webView)
        observers[storeID] = observer
        store.httpCookieStore.add(observer)
        Task { await observer.refresh() }
    }
    private init(store: WKWebsiteDataStore, surface: String, storeID: String, webView: WKWebView?) {
        self.store = store; self.surface = surface; self.storeID = storeID; self.webView = webView
    }
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { Task { await refresh() } }
    private func refresh() async {
        generation += 1; let current = generation
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        guard current == generation else { return }
        let next = cookies.contains { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if surface == "slack" { return cookie.name == "d" && (domain == "slack.com" || domain.hasSuffix(".slack.com")) }
            return (domain == "claude.ai" || domain.hasSuffix(".claude.ai")) && cookie.name.lowercased().contains("session")
        }
        guard next != signedIn else { return }; signedIn = next
        transition += 1; let observedTransition = transition
        if next, let webView {
            // Never search page/body text (which can contain conversations), fetch
            // a profile, or return anything except a validated email scalar.
            let script = """
            (() => {
              for (const selector of ['[data-testid="user-email"]', '[data-qa="user_email"]', 'meta[name="user-email"]']) {
                const element = document.querySelector(selector);
                const email = (element?.getAttribute('content') || element?.textContent || '').trim();
                if (email.length <= 254 && /^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$/.test(email)) return email;
              }
              return null;
            })()
            """
            let observedEmail = (try? await webView.evaluateJavaScript(script)) as? String
            guard signedIn, transition == observedTransition else { return }
            email = observedEmail
        }
        LocalEvents.shared.record(next ? "account.sign_in" : "account.sign_out", surface: surface, target: storeID, props: ["email": email as Any? ?? NSNull()])
        if !next { email = nil }
    }
}
