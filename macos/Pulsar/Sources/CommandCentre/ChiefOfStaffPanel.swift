import AppKit
import Combine
import Darwin
import CryptoKit
import SwiftUI
import WebKit

/// The Chief of Staff chat: claude.ai/code as a top-level web view, so the user can
/// type to their Chief of Staff session (Remote Control on) and watch replies stream.
///
/// It has its own persistent WebKit store, separate from Slack's, so the claude.ai
/// sign-in is remembered across launches and signing out clears only this panel.
@MainActor
final class ChiefOfStaffWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    // WebKit's master-key hooks (both selector forms exist in current WebKit): answering
    // them keeps WebKit from reading or creating its keychain item. See WebCryptoMasterKey.
    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }

    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoMasterKey.key())
    }

    /// The main web view survives for the app lifetime.
    static let shared = ChiefOfStaffWebModel()
    static let home = URL(string: "https://claude.ai/code")!
    // Fixed so the login survives rebuilds; distinct from Slack's store identifier.
    private static let storeID = UUID(uuidString: "4E7A2C1B-93D5-4F60-8B2E-7C1D5A9F3E84")!
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private var navigationReasons: [ObjectIdentifier: String] = [:]
    private var signInSheets: [ObjectIdentifier: (window: NSWindow, webView: WKWebView)] = [:]
    private var blankPopupBootstraps: Set<ObjectIdentifier> = []
    /// Frame sources from the CSP of each document this web view loaded (see FrameSourcePolicy).
    private var frameSources: [ObjectIdentifier: FrameSourcePolicy] = [:]
    private var urlObservation: NSKeyValueObservation?
    /// Keeps the claude.ai page zoom on the Interface size setting, live.
    private var pageZoomWatch: AnyCancellable?
    private var signInGeneration = 0
    private var seatGeneration = 0
    private var seatWatcher: DispatchSourceFileSystemObject?
    private var seatDebounce: Task<Void, Never>?
    /// Also used by the explicitly opted-in, read-only artifact snapshot harness.
    /// Keep the identifier in one place so captures use the app's existing sign-in.
    static func persistentWebsiteDataStore(account: ClaudeAccount = .default) -> WKWebsiteDataStore {
        let identifier = websiteDataStoreIdentifier(account: account)
        let store = WKWebsiteDataStore(forIdentifier: identifier)
        WebAccountEvents.observe(store, surface: "chat", storeID: identifier.uuidString)
        return store
    }
    static func websiteDataStoreIdentifier(account: ClaudeAccount) -> UUID {
        // Default retains the existing signed-in store. Named accounts never borrow its login.
        guard account != .default else { return storeID }
        let bytes = Array(SHA256.hash(data: Data((storeID.uuidString + ":" + account.name).utf8)).prefix(16))
        let identifier = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                     bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return identifier
    }
    private lazy var websiteDataStore = UISnapshotMode.enabled ? WKWebsiteDataStore.nonPersistent() : ChiefOfStaffWebModel.persistentWebsiteDataStore()
    var store: WKWebsiteDataStore { websiteDataStore }
    let chatProcessPool = WKProcessPool()

    /// The Chief of Staff session, if ~/.claude/command-centre.json names one.
    @Published private(set) var chiefOfStaffSessionId: String?
    /// claude.ai/code address of that session's Remote Control link, when the desktop
    /// app's session record has one; otherwise the claude.ai/code session list.
    @Published private(set) var sessionURL = ChiefOfStaffWebModel.home
    @Published private(set) var webView: WKWebView?

    @Published private(set) var viewingSession = false
    @Published private(set) var pasteNotice: String?
    private var pasteHint: String?
    @Published private(set) var contextSessionId: String?
    private var pendingContext: String?
    @Published private(set) var pendingVoiceDraft: String? {
        didSet {
            VoiceDraftRecovery.shared.draft = pendingVoiceDraft
            VoiceDraftRecovery.shared.insert = { [weak self] in self?.insertPendingVoiceDraft() }
        }
    }
    private var voiceReplyTask: Task<Void, Never>?
    private var injectedVoicePage: VoiceComposerPage?
    private var voiceCoordinator = ComposerCoordinator.shared

    /// An isolated page port skips seat discovery, stores, watchers and live navigation.
    init(voicePage: VoiceComposerPage, sessionURL: URL, coordinator: ComposerCoordinator,
         store: WKWebsiteDataStore? = nil, interfaceScale: InterfaceScaleStore = .shared) {
        injectedVoicePage = voicePage; voiceCoordinator = coordinator
        super.init()
        followInterfaceScale(interfaceScale)
        self.sessionURL = sessionURL
        if let store { websiteDataStore = store }
    }
    private(set) var documentGeneration = 0

    /// The page zoom for an Interface size value (1.0 is the designed size).
    static func pageZoom(for scale: Double) -> CGFloat { CGFloat(InterfaceScale.clamp(scale)) }

    /// Applies the Interface size to the claude.ai web view now, to each web view the
    /// module creates, and again whenever the setting changes.
    private func followInterfaceScale(_ store: InterfaceScaleStore) {
        pageZoomWatch = store.$scale.combineLatest($webView)
            .sink { scale, webView in
                let zoom = Self.pageZoom(for: scale)
                if let webView, webView.pageZoom != zoom { webView.pageZoom = zoom }
            }
    }

    func openSession(_ url: URL) {
        guard SessionLink.developerActions() else { return }
        Task {
            do { try await ComposerCoordinator.shared.acquire() } catch { return }
            defer { ComposerCoordinator.shared.release() }
            guard await navigatePreservingDraft(to: url) else { return }
            seatGeneration += 1
            pendingContext = nil
            pasteNotice = nil
            viewingSession = true
        }
    }
    func dismissPasteNotice() { pasteNotice = nil }

    private func reportNavigationNotice(_ message: String) {
        pasteNotice = message
        ActionActivity.shared.record(kind: "Chat", title: "Pulsar", outcome: message)
    }

    private func hasDraft() async -> Bool {
        guard let webView else { return false }
        let value = try? await webView.evaluateJavaScript("""
            (() => { \(OrchestratorComposer.findEditor)
                return !editor || !!(editor.value ?? editor.innerText ?? '').trim(); })()
            """) as? Bool
        return value ?? true // navigation fails closed when a draft cannot be checked
    }
    private func navigatePreservingDraft(to url: URL) async -> Bool {
        guard !NativeChatSettings.enabled() else { return false }
        if webView?.url == url { return true }
        if await hasDraft() { reportNavigationNotice("Draft retained — finish or clear it before changing conversations"); return false }
        if let webView { webView.load(URLRequest(url: url)) }
        else { createMainWebView(at: url) }
        return true
    }
    func reloadPreservingDraft() {
        Task {
            do { try await ComposerCoordinator.shared.acquire() } catch { return }
            defer { ComposerCoordinator.shared.release() }
            guard !(await hasDraft()) else { reportNavigationNotice("Draft retained — finish or clear it before reloading"); return }
            webView?.reload()
        }
    }

    private var chatActivityID = UUID().uuidString
    private var chatTitle = "Session"

    /// Stage in the visible Orchestrator composer. Voice input is always staged for review, never sent.
    func stageVoiceText(_ text: String, reply: @escaping (String) -> Void) async -> String? {
        if !text.isEmpty {
            pendingVoiceDraft = [pendingVoiceDraft, text].compactMap { $0 }.joined(separator: "\n")
        }
        guard let payload = pendingVoiceDraft else {
            VoiceInputLog.event("composer route: empty draft")
            return nil
        }
        VoiceInputLog.event("composer coordinator acquire requested")
        guard !Task.isCancelled, voiceCoordinator.tryAcquire() else {
            VoiceInputLog.event("composer coordinator acquire failed: busy or cancelled")
            return retainVoiceDraft(reason: "coordinator unavailable")
        }
        VoiceInputLog.event("composer coordinator acquired")
        defer { voiceCoordinator.release() }
        let page = injectedVoicePage ?? webView.map { web in
            VoiceComposerPage(webView: web, generation: { [weak self] in self?.documentGeneration ?? -1 })
        }
        let currentURL = page?.url()
        let same = VoiceConversation.same(currentURL, sessionURL)
        VoiceInputLog.event("composer URL compare current=\(VoiceConversation.normalized(currentURL)) expected=\(VoiceConversation.normalized(sessionURL)) sameConversation=\(same)")
        guard let page, !page.isLoading(), let url = currentURL, Self.isClaude(url), !Self.isSignInPage(url) else {
            return retainVoiceDraft(reason: "page unavailable, loading or sign-in")
        }
        VoiceInputLog.event(same ? "composer route: same conversation" : "composer route: visible claude.ai composer fallback")
        let generation = page.generation()
        let baseline = WebVoiceReply.Snapshot(try? await page.evaluate(WebVoiceReply.snapshotScript))
        VoiceInputLog.event("composer reply snapshot available=\(baseline != nil)")
        guard !Task.isCancelled, generation == page.generation(), VoiceConversation.samePage(page.url(), url) else {
            return retainVoiceDraft(reason: "document changed before insertion")
        }
        page.focus()
        let inserted: String
        do { inserted = try await page.evaluate(OrchestratorComposer.voiceInsertion(payload)) as? String ?? "invalid-result" }
        catch {
            VoiceInputLog.event("composer insertion result=evaluation-failed")
            return retainVoiceDraft(reason: "insertion evaluation failed")
        }
        VoiceInputLog.event("composer insertion result=\(inserted) adapter=\(OrchestratorComposer.voiceAdapterVersion)")
        guard inserted == "inserted", generation == page.generation(), VoiceConversation.samePage(page.url(), url) else {
            return retainVoiceDraft(reason: "insertion \(inserted) or document changed")
        }
        // A second transcript can arrive during JS evaluation. Remove only the inserted prefix.
        if pendingVoiceDraft == payload { pendingVoiceDraft = nil }
        else if let pendingVoiceDraft, pendingVoiceDraft.hasPrefix(payload + "\n") {
            self.pendingVoiceDraft = String(pendingVoiceDraft.dropFirst(payload.count + 1))
        }
        let notice = "Voice draft inserted — review and press Enter in Pulsar chat."
        VoiceInputLog.event("composer staged and focused for review")
        // Replacing an unsent draft's watch prevents two spoken summaries for one turn.
        voiceReplyTask?.cancel()
        if let baseline, injectedVoicePage == nil {
            voiceReplyTask = Task { [weak self] in
                var watch = WebVoiceReply(text: payload, baseline: baseline)
                while !Task.isCancelled {
                    do { try await SafeSleep.sleep(.seconds(1)) } catch { return }
                    guard self != nil, page.generation() == generation, VoiceConversation.samePage(page.url(), url) else { return }
                    guard let snapshot = WebVoiceReply.Snapshot(try? await page.evaluate(WebVoiceReply.snapshotScript)) else { continue }
                    if let text = watch.update(snapshot, now: Date()) { reply(text); return }
                }
            }
        }
        pasteNotice = pendingVoiceDraft == nil ? notice : "Voice draft retained"
        // Opening the Voice help popover on success would steal Enter from the composer.
        return pendingVoiceDraft == nil ? nil : "Voice draft retained"
    }

    private func retainVoiceDraft(reason: String) -> String {
        VoiceInputLog.event("composer Voice draft retained: \(reason)")
        pasteNotice = "Voice draft retained"
        return "Voice draft retained"
    }

    func insertPendingVoiceDraft() {
        guard pendingVoiceDraft != nil else { return }
        Task { _ = await stageVoiceText("") { VoiceChatService.shared.enqueueReply($0) } }
    }

    /// `hint` is the row's own words, shown once the draft is in the composer.
    func accept(_ context: String, sessionId: String, title: String = "Session", hint: String? = nil) {
        if NativeChatSettings.enabled() {
            NativeChatModel.shared.stage(context)
            return
        }
        chatActivityID = UUID().uuidString
        chatTitle = title
        ActionActivity.shared.record(id: chatActivityID, kind: "Chat", title: title, outcome: "Copied · opening Pulsar")
        contextSessionId = sessionId
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(context, forType: .string)
        pendingContext = context
        pasteHint = hint
        pasteNotice = "Copied — paste into Pulsar"
        goHome()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pasteContextIfReady()
        }
    }

    func pasteContextIfReady() {
        guard !loading, let context = pendingContext, let webView else { return }
        _ = webView.window?.makeFirstResponder(webView)
        pendingContext = nil
        let activityID = chatActivityID
        let title = chatTitle, hint = pasteHint
        Task { @MainActor in
            do { try await ComposerCoordinator.shared.acquire() } catch { return }
            defer { ComposerCoordinator.shared.release() }
            let generation = self.documentGeneration
            guard let url = webView.url, Self.isClaude(url), url.path.hasPrefix("/code/") else {
                self.copiedFallback(context: context, id: activityID, title: title, hint: hint); return
            }
            guard webView.url == self.sessionURL else {
                self.copiedFallback(context: context, id: activityID, title: title, hint: hint); return
            }
            // draftInsertion wraps OrchestratorComposer.insertion(context) in a
            // versioned page-shape check and never dispatches a Send event.
            let result = try? await webView.evaluateJavaScript(OrchestratorComposer.draftInsertion(context)) as? String
            if result == "inserted", self.documentGeneration == generation, webView.url == self.sessionURL {
                self.pasteNotice = hint
                self.recordChatInserted(id: activityID, title: title); return
            }
            self.copiedFallback(context: context, id: activityID, title: title, hint: hint)
        }
    }

    private func recordChatInserted(id: String, title: String) {
        ActionActivity.shared.record(id: id, kind: "Chat", title: title, outcome: "Added to Pulsar")
    }

    private func copiedFallback(context: String, id: String, title: String, hint: String?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(context, forType: .string)
        ActionActivity.shared.record(id: id, kind: "Chat", title: title, outcome: "Copied · paste into Pulsar",
                                     retry: { [weak self] in
                                         guard let self else { return }
                                         self.chatActivityID = id; self.chatTitle = title; self.pasteHint = hint
                                         self.pendingContext = context; self.pasteContextIfReady()
                                     })
        pasteNotice = "Copied — paste into Pulsar"
        NSLog("Pulsar Chat: composer insertion unavailable; copied context for manual paste")
    }

    /// Resolve the actual configured Orchestrator, including when another session was opened.
    /// Never creates a conversation or sends to an arbitrary composer on the session list.
    func acceptedWebView(expectedURL: URL) async -> WKWebView? {
        guard !signingOut, pendingContext == nil else { return nil }
        let session = await Task.detached(priority: .utility) { Self.discoverSession() }.value
        guard let url = session.url, url == expectedURL, Self.isClaude(url), url.path.hasPrefix("/code/") else { return nil }
        chiefOfStaffSessionId = session.id
        sessionURL = url
        guard await navigatePreservingDraft(to: url) else { return nil }
        viewingSession = false
        let deadline = Date().addingTimeInterval(10)
        while let webView, Date() < deadline {
            guard !signingOut, pendingContext == nil else { return nil }
            if webView.url == url && !webView.isLoading {
                // The document can finish before the SPA mounts its composer.
                let ready = try? await webView.evaluateJavaScript("""
                    (() => { \(OrchestratorComposer.findEditor) return !!editor; })()
                    """) as? Bool
                if ready == true { return webView }
            }
            do { try await SafeSleep.sleep(.milliseconds(100)) } catch { return nil }
        }
        return nil
    }

    /// Read-only reconciliation against the frozen original conversation. Never resends.
    func conversationWebView(at url: URL) async -> WKWebView? {
        guard !signingOut, pendingContext == nil, Self.isClaude(url), url.path.hasPrefix("/code/"),
              await navigatePreservingDraft(to: url) else { return nil }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let webView, webView.url == url, !webView.isLoading { return webView }
            do { try await SafeSleep.sleep(.milliseconds(100)) } catch { return nil }
        }
        return nil
    }

    @Published var showSignInHint = false
    @Published var signedIn = false
    @Published var lastSuccessfulLoad: Date?
    @Published var offline = false
    @Published var signingOut = false
    @Published var needsReconnect = false
    @Published var hasFinishedInitialLoad = false
    /// claude.ai has committed its first page, so the web view draws it. The loader goes
    /// away here, not at `didFinish`: claude.ai's window load waits on every subresource
    /// and took 17 s after the commit on 8 Dec 2026.
    @Published var contentShown = false
    @Published var loading = true

    override init() {
        super.init()
        followInterfaceScale(.shared)
        if UISnapshotMode.enabled {
            webView = UISnapshotWebPage.make(label: "claude.ai content")
            hasFinishedInitialLoad = true
            contentShown = true
            loading = false
            return
        }
        store.httpCookieStore.add(self)
        guard !NativeChatSettings.enabled() else { return }
        watchSeatConfig()
        refreshSeat()
    }

    deinit {
        seatDebounce?.cancel()
        seatWatcher?.cancel()
    }

    /// The persistent cookie store survives; the retired chat page does not keep running.
    func suspendLegacyChat() {
        guard !UISnapshotMode.enabled else { return }
        seatGeneration += 1; seatDebounce?.cancel(); seatWatcher?.cancel(); seatWatcher = nil
        voiceReplyTask?.cancel(); voiceReplyTask = nil
        urlObservation = nil
        if let webView { stopAndDetach(webView) }
        webView = nil
    }

    func refreshSeat() { refreshSeat(openSession: false) }

    private func refreshSeat(openSession: Bool) {
        guard !UISnapshotMode.enabled, !NativeChatSettings.enabled() else { return }
        if seatWatcher == nil { watchSeatConfig() }
        seatGeneration += 1
        let generation = seatGeneration
        Task { @MainActor [weak self] in
            let session = await Task.detached(priority: .utility) {
                Self.discoverSession()
            }.value
            guard let self, self.seatGeneration == generation, !NativeChatSettings.enabled() else { return }
            let url = session.url ?? Self.home
            self.chiefOfStaffSessionId = session.id
            self.sessionURL = url
            guard !self.signingOut else { return }
            if self.webView == nil { self.createMainWebView() }
            else if openSession {
                do { try await ComposerCoordinator.shared.acquire() } catch { return }
                _ = await self.navigatePreservingDraft(to: url)
                ComposerCoordinator.shared.release()
            }
            self.pasteContextIfReady()
        }
    }

    private func watchSeatConfig() {
        seatWatcher?.cancel()
        seatWatcher = nil
        let directory = CommandCentreConfig.url.deletingLastPathComponent()
        let descriptor = Darwin.open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        // Watching the parent keeps atomic replacements of command-centre.json observable.
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        source.setCancelHandler { Darwin.close(descriptor) }
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.seatDebounce?.cancel()
                self.seatDebounce = Task { @MainActor [weak self] in
                    do { try await SafeSleep.sleep(nanoseconds: 1_000_000_000) }
                    catch { return }
                    guard let self else { return }
                    self.watchSeatConfig()
                    self.refreshSeat()
                }
            }
        }
        seatWatcher = source
        source.resume()
    }

    private func createMainWebView(at url: URL? = nil) {
        guard webView == nil, !NativeChatSettings.enabled() else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.processPool = chatProcessPool
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Public macOS 14 API: keep hidden, window-attached panes running.
        config.preferences.inactiveSchedulingPolicy = .none
        // Inherit the app's appearance; claude.ai controls its own theme.
        let wv = PanelWebView(frame: .zero, configuration: config)
        wv.onReload = { [weak self] in self?.reloadPreservingDraft() }
        wv.customUserAgent = Self.userAgent
        WebAccountEvents.observe(store, surface: "chat", storeID: Self.websiteDataStoreIdentifier(account: .default).uuidString, webView: wv)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = false
        webView = wv
        urlObservation = wv.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.showSignInHint = self.webView?.url.map(Self.isSignInPage) ?? false
            }
        }
        wv.load(URLRequest(url: url ?? sessionURL))
        if networkMonitor == nil {
            networkMonitor = NetworkReturnMonitor { [weak self] in self?.loadRecovery.networkBecameAvailable() }
        }
    }

    func goHome() {
        guard !signingOut else { return }
        viewingSession = false
        refreshSeat(openSession: true)
    }

    // MARK: Load failure recovery

    private lazy var loadRecovery = OrchestratorLoadRecovery { [weak self] trigger in
        self?.reloadAfterFailure(trigger)
    }
    private var networkMonitor: NetworkReturnMonitor?
    /// Loads started by recovery, for tests and diagnostics.
    private(set) var recoveryLoadCount = 0

    /// What Retry does. After a failed load it always asks for a fresh load of the
    /// Orchestrator; otherwise (signed out, or nothing failed) it goes home as before.
    func retryLoad() {
        guard !signingOut else { return }
        guard needsReconnect || webView == nil else { goHome(); return }
        loadRecovery.retry()
    }

    /// The module bar's Reload: the same page again in the same web view and store, so
    /// the claude.ai session stays signed in. A failed or missing page loads afresh.
    func reloadInPlace() {
        guard !signingOut else { return }
        guard webView?.url != nil, !needsReconnect else { retryLoad(); return }
        reloadPreservingDraft()
    }

    /// The draft-preserving navigation refuses when it cannot find a composer, and a failed
    /// document has none, so recovery loads directly. It only holds back for real typed text.
    private func reloadAfterFailure(_ trigger: OrchestratorLoadRecovery.Trigger) {
        guard !signingOut, !NativeChatSettings.enabled() else { return }
        NSLog("[Pulsar] Pulsar chat recovery load (%@)", String(describing: trigger))
        viewingSession = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await self.voiceCoordinator.acquire() } catch { return }
            defer { self.voiceCoordinator.release() }
            guard !self.signingOut, self.needsReconnect || self.webView == nil else { return }
            if await self.hasTypedDraft() {
                if trigger == .manual { self.reportNavigationNotice("Draft retained — finish or clear it before reloading") }
                return
            }
            self.recoveryLoadCount += 1
            if let webView = self.webView {
                self.navigationReasons[ObjectIdentifier(webView)] = "retry"
                webView.stopLoading()
                webView.load(URLRequest(url: self.sessionURL))
            } else {
                self.createMainWebView(at: self.sessionURL)
            }
        }
    }

    /// True only when a composer exists and holds text. No document or no composer: no draft.
    private func hasTypedDraft() async -> Bool {
        guard let webView, webView.url != nil else { return false }
        let value = try? await webView.evaluateJavaScript("""
            (() => { \(OrchestratorComposer.findEditor)
                return !!editor && !!(editor.value ?? editor.innerText ?? '').trim(); })()
            """) as? Bool
        return value ?? false
    }

    private func loadFailed(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        loading = false; needsReconnect = true
        PulsarPerformance.preloadFinished("Pulsar")
        loadRecovery.didFail()
    }

    // MARK: Session lookup (read-only)

    private nonisolated static func discoverSession() -> (id: String?, url: URL?) {
        let id = readChiefOfStaffSessionId()
        return (id, id.flatMap(remoteSessionURL(forLocalId:)))
    }

    /// Open without following symlinks or blocking on FIFOs, then validate the
    /// actual descriptor. Even a file that grows during the read is capped at 1 MB.
    private nonisolated static func readSessionJSON(at url: URL) -> [String: Any]? {
        let limit = 1_048_576
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= limit,
              let data = try? handle.read(upToCount: limit),
              fstat(descriptor, &info) == 0, info.st_size == data.count else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The seat the panel shows. Re-read on every config change, so a rotation's atomic
    /// rewrite of command-centre.json re-points the panel.
    nonisolated static func readChiefOfStaffSessionId(configURL url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/command-centre.json")) -> String? {
        guard let json = readSessionJSON(at: url),
              let id = json["chiefOfStaffSessionId"] as? String,
              id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { return nil }
        return id
    }

    /// The desktop app records a Remote Control session's claude.ai id under
    /// `bridgeSessionIds` in its per-session file. Use the newest one, if any.
    nonisolated static func remoteSessionURL(forLocalId id: String) -> URL? {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        guard let accounts = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        var best: (date: Date, bridge: String)?
        for account in accounts {
            guard let orgs = try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil) else { continue }
            for org in orgs {
                let file = org.appendingPathComponent("\(id).json")
                guard let json = readSessionJSON(at: file),
                      json["remoteControlUserEnabled"] as? Bool == true,
                      let bridge = (json["bridgeSessionIds"] as? [String])?.last,
                      bridge.range(of: #"\Asession_[A-Za-z0-9]{1,128}\z"#, options: .regularExpression) != nil
                else { continue }
                let modified = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
                if best == nil || modified > best!.date { best = (modified, bridge) }
            }
        }
        return best.flatMap { URL(string: "https://claude.ai/code/\($0.bridge)") }
    }

    // MARK: Sign-in state

    func refreshSignIn() async {
        guard !signingOut else { return }
        let generation = signInGeneration
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        guard !self.signingOut, self.signInGeneration == generation else { return }
        let claudeCookies = cookies.filter {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domain == "claude.ai" || domain.hasSuffix(".claude.ai")
        }
        // If sessionKey is absent, assume another session-named claude.ai cookie indicates sign-in.
        self.signedIn = claudeCookies.contains { $0.name == "sessionKey" }
            || claudeCookies.contains { $0.name.lowercased().contains("session") }
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { Task { await refreshSignIn() } }

    /// Clears only this panel's store; Slack's sign-in is untouched.
    func signOut() {
        voiceReplyTask?.cancel(); voiceReplyTask = nil
        guard !signingOut else { return }
        signingOut = true
        signInGeneration += 1
        signedIn = false
        hasFinishedInitialLoad = false
        contentShown = false
        needsReconnect = false
        for child in Array(signInSheets.values) {
            stopAndDetach(child.webView)
            child.window.contentView = nil
            child.window.sheetParent?.endSheet(child.window)
            child.window.orderOut(nil)
        }
        signInSheets.removeAll()
        blankPopupBootstraps.removeAll()
        webView?.stopLoading()
        showSignInHint = false
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            guard let self else { return }
            self.signedIn = false
            self.signingOut = false
            self.webView?.load(URLRequest(url: URL(string: "https://claude.ai/login")!))
        }
    }

    private func stopAndDetach(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    // MARK: Navigation policy

    static func isClaude(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "claude.ai"
    }

    private static func isSignInPage(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return isSignInHost(url) || (isClaude(url)
            && (path.contains("login") || path.contains("signin") || path.contains("magic-link")))
    }

    private static func isSignInHost(_ url: URL) -> Bool {
        guard url.scheme == "https", let h = url.host?.lowercased() else { return false }
        // Google and Apple are the additional sign-in destinations. Email/code
        // sign-in and magic-link callbacks stay on the exact claude.ai host.
        return h == "accounts.google.com" || h == "appleid.apple.com"
    }

    /// Frame sources claude.ai's own Content-Security-Policy declares for sign-in checks and
    /// billing (read from the live login page, 30 Nov 2026). Without them its browser check
    /// ("Couldn't verify your browser") can never load. Frames only, never top-level pages.
    private static func isClaudeFrameSource(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        if host.hasSuffix(".claude.ai") || host.hasSuffix(".hcaptcha.com") { return true }
        return ["challenges.cloudflare.com", "hcaptcha.com", "js.stripe.com", "m.stripe.network",
                "b.stripecdn.com", "r.stripe.com"].contains(host)
    }

    private static func isArtifactOrPreviewHost(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        // Exact production sandbox hosts from claude.ai's frame-src CSP and
        // renderer configuration; these must never become top-level destinations.
        switch host {
        case "www.claudeusercontent.com", "gdrive.claudeusercontent.com",
             "repl.claudeusercontent.com", "pages.claudeusercontent.com":
            return true
        default:
            return false
        }
    }

    /// The one subframe rule: claude.ai and its known sandbox/sign-in frames, plus whatever
    /// the loaded pages' own frame-src allows (artifacts get a host of their own each).
    static func subframeAllowed(_ url: URL, pagePolicy: FrameSourcePolicy?) -> Bool {
        isClaude(url) || isArtifactOrPreviewHost(url) || isClaudeFrameSource(url) || pagePolicy?.allows(url) == true
    }

    private static func isAllowedDestination(_ url: URL) -> Bool {
        isClaude(url) || isSignInHost(url)
    }

    private static func isBlankPopupBootstrap(_ action: WKNavigationAction) -> Bool {
        guard action.request.url?.absoluteString == "about:blank",
              action.targetFrame == nil,
              let opener = action.sourceFrame.request.url else { return false }
        return isAllowedDestination(opener)
    }


    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "chat")
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "chat")
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if WebDownloads.wantsDownload(action) { return decisionHandler(.download) }
        if action.targetFrame?.isMainFrame == true {
            navigationReasons[ObjectIdentifier(webView)] = String(describing: action.navigationType)
        }
        guard !signingOut, let url = action.request.url else { return decisionHandler(.cancel) }
        let childID = ObjectIdentifier(webView)
        // Blank and srcdoc subframes inherit the page's origin; claude.ai's sign-in check
        // and widgets create them first. (Top-level about:blank stays limited to pop-ups.)
        if action.targetFrame?.isMainFrame == false, url.scheme == "about" {
            return decisionHandler(.allow)
        }
        if url.absoluteString == "about:blank" {
            if (webView as? PanelWebView)?.memoryPressureBlank == true { return decisionHandler(.allow) }
            let initialChildLoad = blankPopupBootstraps.remove(childID) != nil
                && action.targetFrame?.isMainFrame == true
            if Self.isBlankPopupBootstrap(action) || initialChildLoad {
                return decisionHandler(.allow)
            }
            return decisionHandler(.cancel)
        }
        blankPopupBootstraps.remove(childID)
        let isSubframe = action.targetFrame?.isMainFrame == false
        let allowed = isSubframe
            ? Self.subframeAllowed(url, pagePolicy: frameSources[childID])
            : Self.isAllowedDestination(url)
        guard allowed else {
            NSLog("[Pulsar] Pulsar chat panel cancelled %@ %@%@", isSubframe ? "subframe" : "page",
                  url.host ?? url.scheme ?? "?", "/" + url.pathComponents.dropFirst().prefix(2).joined(separator: "/"))
            if url.scheme == "https", action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    /// Collects each allowed document's frame-src, so the artifact frames claude.ai names for
    /// that page (one subdomain per artifact) can load. A new main-frame page resets the set.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if WebDownloads.wantsDownload(response) { return decisionHandler(.download) }
        let id = ObjectIdentifier(webView)
        if response.isForMainFrame { frameSources[id] = FrameSourcePolicy() }
        if let http = response.response as? HTTPURLResponse, let url = http.url,
           let csp = http.value(forHTTPHeaderField: "Content-Security-Policy") {
            frameSources[id, default: FrameSourcePolicy()].add(cspHeader: csp, documentURL: url)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let host = origin.host.lowercased()
        decisionHandler(origin.protocol == "https" && (host == "claude.ai" || host.hasSuffix(".claude.ai")) ? .prompt : .deny)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window = webView.window {
            panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        if let window = webView.window { alert.beginSheetModal(for: window) { _ in completionHandler() } }
        else { alert.runModal(); completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        if let window = webView.window {
            alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    /// Sign-in pop-ups (often about:blank first, location set afterwards) get a child
    /// view in a sheet, exactly as the Slack panel does.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !signingOut, let url = action.request.url else { return nil }
        let blankPopup = Self.isBlankPopupBootstrap(action)
        guard blankPopup || Self.isAllowedDestination(url) else {
            if url.scheme == "https", action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
            return nil
        }
        guard let parent = webView.window else { return nil }
        let child = WKWebView(frame: .zero, configuration: configuration)
        child.customUserAgent = Self.userAgent
        child.navigationDelegate = self
        child.uiDelegate = self
        child.allowsBackForwardNavigationGestures = false
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView: WebSignInSheet(webView: child, close: { [weak self, weak child] in
            if let child { self?.webViewDidClose(child) }
        }))
        let childID = ObjectIdentifier(child)
        signInSheets[childID] = (sheet, child)
        if blankPopup { blankPopupBootstraps.insert(childID) }
        parent.beginSheet(sheet) { [weak self, weak child] _ in
            sheet.orderOut(nil)
            sheet.contentView = nil
            if let child {
                self?.stopAndDetach(child)
                self?.signInSheets.removeValue(forKey: ObjectIdentifier(child))
                self?.blankPopupBootstraps.remove(ObjectIdentifier(child))
            }
        }
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        let childID = ObjectIdentifier(webView)
        guard let child = signInSheets.removeValue(forKey: childID) else { return }
        blankPopupBootstraps.remove(childID)
        stopAndDetach(webView)
        child.window.contentView = nil
        child.window.sheetParent?.endSheet(child.window)
        child.window.orderOut(nil)
    }

    private(set) var navigationStartCount = 0

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard (webView as? PanelWebView)?.memoryPressureBlank != true else { return }
        navigationStartCount += 1
        NSLog("[Pulsar] Pulsar chat navigation %@", navigationReasons.removeValue(forKey: ObjectIdentifier(webView)) ?? "request")
        guard webView === self.webView else { return }
        documentGeneration += 1
        loading = true
        needsReconnect = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        offline = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut].contains((error as NSError).code)
        loadFailed(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        offline = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut].contains((error as NSError).code)
        loadFailed(webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadFailed(webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard (webView as? PanelWebView)?.memoryPressureBlank != true, webView === self.webView,
              webView.url?.absoluteString != "about:blank" else { return }
        contentShown = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard (webView as? PanelWebView)?.memoryPressureBlank != true else { return }
        guard webView === self.webView else { return }
        needsReconnect = false
        loading = false
        pasteContextIfReady()
        hasFinishedInitialLoad = true
        contentShown = true
        lastSuccessfulLoad = Date(); offline = false
        loadRecovery.didSucceed()
        PulsarPerformance.preloadFinished("Pulsar")
        Task { await refreshSignIn() }
    }
}

extension ChiefOfStaffWebModel {
    /// Email sign-in on claude.ai can arrive as a link; pasting it here opens it in this
    /// panel's own store, so the session lands in Pulsar rather than the browser.
    /// Only https://claude.ai links are accepted.
    @discardableResult
    func openSignInLink(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host?.lowercased() == "claude.ai",
              let webView else { return false }
        webView.load(URLRequest(url: url))
        return true
    }
}

/// "Paste a sign-in link" — Pulsar's own field, never part of the page.
private struct SignInLinkField: View {
    let open: (String) -> Bool
    @State private var text = ""
    @State private var rejected = false

    var body: some View {
        HStack(spacing: 6) {
            TextField("Paste a sign-in link from your email", text: $text)
                .textFieldStyle(.roundedBorder).pulsarText(.label)
                .onSubmit(submit)
            EventButton(id: "ChiefOfStaffPanel.open", surface: "chat", "Open", action: submit).pulsarText(.label).disabled(text.isEmpty)
        }
        .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xs)
        .overlay(alignment: .bottomLeading) {
            if rejected {
                Text("Only claude.ai sign-in links work here.").pulsarText(.label)
                    .foregroundStyle(DesignTokens.textSecondary).offset(x: 10, y: 12)
            }
        }
    }

    private func submit() {
        rejected = !open(text)
        if !rejected { text = "" }
    }
}

struct ChiefOfStaffPanel: View {
    @ObservedObject var model: ChiefOfStaffWebModel
    @AppStorage("orchestrator.sidebarHintDismissed") private var sidebarHintDismissed = false

    var body: some View {
        VStack(spacing: 0) {
            if let notice = model.pasteNotice, model.pendingVoiceDraft == nil {
                HStack {
                    Text(notice).font(.caption).accessibilityIdentifier("orchestrator-draft-notice")
                    Spacer()
                    EventButton(id: "ChiefOfStaffPanel.dismiss", surface: "chat", "Dismiss") { model.dismissPasteNotice() }.buttonStyle(GhostButtonStyle())
                }.padding(10).background(DesignTokens.accentTint)
                    .accessibilityElement(children: .contain)
            }
            // No page-loaded or status strip (Justin, 8 Dec 2026): the web view fills the
            // module. Reload is in the module bar; a failed load shows inside the web area.
            if let draft = model.pendingVoiceDraft {
                VoiceDraftToast(draft: draft) { model.insertPendingVoiceDraft() }
            }
            if model.showSignInHint {
                Text("Use email sign-in here — Google and Apple buttons may not work inside apps.")
                    .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5).padding(.horizontal, DesignTokens.Space.xs)
                    .background(DesignTokens.surfaceAlt)
                SignInLinkField { model.openSignInLink($0) }
            }
            if model.signedIn && !sidebarHintDismissed {
                // claude.ai remembers its own sidebar/rail state in this panel's store, so
                // hiding it once with claude.ai's own button sticks. Pulsar never scripts it.
                HStack(spacing: 6) {
                    Text("Hide claude.ai's sidebar with its own button. It stays hidden here.")
                        .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    EventButton(id: "ChiefOfStaffPanel.got_it", surface: "chat", "Got it") { sidebarHintDismissed = true }
                        .pulsarText(.label).buttonStyle(GhostButtonStyle())
                }
                .padding(.vertical, 5).padding(.horizontal, DesignTokens.Space.sm)
                .background(DesignTokens.surfaceAlt)
            }
            if let webView = model.webView {
                SlackWebView(webView: webView)
                    .id(ObjectIdentifier(webView))
                    .onAppear { model.pasteContextIfReady() }
                    // The pane has no toolbar; this is the only way back from a session opened here.
                    .overlay(alignment: .topLeading) {
                        if model.viewingSession {
                            EventButton(id: "ChiefOfStaffPanel.back_to_orchestrator", surface: "chat", "Back to Pulsar") { model.goHome() }
                                .buttonStyle(SecondaryButtonStyle())
                                .padding(DesignTokens.Space.sm)
                        }
                    }
                    // No loading state over claude.ai (Justin, 8 Dec 2026): the page shows and
                    // loads in place. Only a failed load puts something over it.
                    .overlay {
                        if WebModuleOverlay.claudeState(failed: model.needsReconnect) == .failed {
                            ErrorState(text: model.offline ? "You’re offline. Pulsar will load when you’re back online."
                                                : "Pulsar couldn’t load. Check your connection and try again.") { model.retryLoad() }
                        }
                    }
            } else {
                // The web view is created on the next turn; nothing to cover until then.
                DesignTokens.surface
            }
        }
        .background(DesignTokens.surface)
        .foregroundStyle(DesignTokens.text)
        .onAppear {
            model.refreshSeat()
            // Daily seat rotation: the first panel open after the day's boundary starts a fresh seat.
            SeatRotationService.shared.check(.panelOpen)
        }
        .onDisappear { if NativeChatSettings.enabled() { model.suspendLegacyChat() } }
    }
}
