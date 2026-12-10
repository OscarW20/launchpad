#if os(macOS)
import SwiftUI
import WebKit
import LaunchpadCore

/// The Settings switch "Unrestricted built-in browser" (on by default). On: bots can open file:, data: and javascript: addresses and
/// upload any file. Off: only web pages, the upload blocklist and the size cap. Either way the app's browser-control port stays closed
/// and a bot's tabs stay its own.
enum WebPaneAccess {
    static var unrestricted: Bool {
        get { UserDefaults.standard.object(forKey: "webPaneUnrestricted") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "webPaneUnrestricted") }
    }
}

/// One tab in the built-in browser: a web view, plus what the tab strip shows about it.
@MainActor
final class WebTab: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let id: String
    let webView: WKWebView
    private var observers: [NSKeyValueObservation] = []
    var onChange: (() -> Void)?

    init(id: String, dataStore: WKWebsiteDataStore, rules: WKContentRuleList? = nil) {
        self.id = id
        let config = WKWebViewConfiguration()
        // Page scripts can't reach the app's browser-control port either (see `WebPaneCenter.ensureRules`).
        if let rules { config.userContentController.add(rules) }
        // The default store is saved on disk, so sign-ins survive a restart (and are shared by every tab).
        config.websiteDataStore = dataStore
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        observers = [
            webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.onChange?() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.onChange?() } },
            webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.onChange?() } },
        ]
    }

    // MARK: Dialogs a page raises (alert, confirm, prompt). A bot answers with the `dialog` action; if nobody does in a minute the
    // box is dismissed so the page isn't stuck for good.
    struct Dialog { var kind: String; var message: String; var answer: (Bool, String?) -> Void }
    private(set) var dialog: Dialog?

    private func raise(_ kind: String, _ message: String, answer: @escaping (Bool, String?) -> Void) {
        dialog?.answer(false, nil)
        dialog = Dialog(kind: kind, message: message, answer: answer)
        onChange?()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if let self, self.dialog?.message == message, self.dialog?.kind == kind { self.resolveDialog(accept: false, text: nil) }
        }
    }

    /// Answers the open dialog. False if there isn't one.
    @discardableResult func resolveDialog(accept: Bool, text: String?) -> Bool {
        guard let d = dialog else { return false }
        dialog = nil
        d.answer(accept, text)
        onChange?()
        return true
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        raise("alert", message) { _, _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        raise("confirm", message) { ok, _ in completionHandler(ok) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        raise("prompt", prompt) { ok, text in completionHandler(ok ? (text ?? defaultText ?? "") : nil) }
    }
    /// A file box you click yourself. Bots use the `upload` action, which sets the file directly.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.begin { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    // MARK: Downloads (a link or button that sends a file). They go to `downloadDir`, the owning bot's workspace/downloads.
    var downloadDir: URL?
    private(set) var downloaded: [URL] = []
    private(set) var downloadFailure: String?
    private var pendingTarget: [ObjectIdentifier: URL] = [:]

    // MARK: Load results, so `goto` can say a page didn't load instead of reporting success.
    private(set) var loadFailure: String?
    private(set) var httpStatus: Int?

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadFailure = nil
        httpStatus = nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { record(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { record(error) }

    private func record(_ error: Error) {
        let e = error as NSError
        // A page that redirects or starts another load cancels the first; that isn't a failure. A download takes over the same way.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        loadFailure = Self.describe(e)
        onChange?()
    }

    static func describe(_ e: NSError) -> String {
        if e.domain == "WebKitErrorDomain", e.code == 103 { return "the browser doesn't allow that port." }
        guard e.domain == NSURLErrorDomain else { return e.localizedDescription }
        switch e.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "that site's name wasn't found. Check the address."
        case NSURLErrorCannotConnectToHost: return "couldn't connect to that site (nothing is answering there)."
        case NSURLErrorTimedOut: return "the site took too long to answer."
        case NSURLErrorNotConnectedToInternet: return "this Mac is offline."
        case NSURLErrorNetworkConnectionLost: return "the connection dropped."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected:
            return "the secure connection failed (\(e.localizedDescription))."
        default: return e.localizedDescription
        }
    }

    /// Why the last load didn't work, if it didn't: it failed outright, or the site answered an error page.
    var loadProblem: String? {
        if let loadFailure { return loadFailure }
        if let httpStatus, httpStatus >= 400 { return "the site answered \(httpStatus). Use `read` to see what it says." }
        return nil
    }

    /// Redirects and links go through the same address check as `goto`: nothing may reach the app's browser-control port, however it's
    /// spelled or named. Only an address using that port is looked up.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url, url.port == SharedBrowser.defaultPort else { return .allow }
        if await WebPaneService.checkURLResolved(url.absoluteString).url == nil {
            loadFailure = "that address is the app's own browser-control port, which bots can't open."
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse { httpStatus = http.statusCode }
        let disposition = ((navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
        decisionHandler(disposition.hasPrefix("attachment") || !navigationResponse.canShowMIMEType ? .download : .allow)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let dir = downloadDir ?? (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = (suggestedFilename as NSString).lastPathComponent
        var target = dir.appendingPathComponent(name.isEmpty ? "download" : name)
        var n = 1
        while FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent("\((name as NSString).deletingPathExtension) \(n)").appendingPathExtension((name as NSString).pathExtension)
            n += 1
        }
        pendingTarget[ObjectIdentifier(download)] = target
        completionHandler(target)
    }
    func downloadDidFinish(_ download: WKDownload) {
        if let t = pendingTarget.removeValue(forKey: ObjectIdentifier(download)) { downloaded.append(t) }
        onChange?()
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        pendingTarget[ObjectIdentifier(download)] = nil
        downloadFailure = error.localizedDescription
        onChange?()
    }
    func clearDownloadFailure() { downloadFailure = nil }

    /// Opens an address the right way for its kind: a file: address needs read access to its folder, a javascript: address runs in the
    /// page, anything else loads normally.
    func load(_ url: URL) {
        switch url.scheme?.lowercased() {
        case "file": webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        case "javascript":
            let source = String(url.absoluteString.dropFirst("javascript:".count)).removingPercentEncoding ?? ""
            webView.evaluateJavaScript(source) { _, _ in }
        default: webView.load(URLRequest(url: url))
        }
    }

    var title: String { webView.title ?? "" }
    var url: String { webView.url?.absoluteString ?? "" }

    /// A page that wants a new window opens in this tab instead (a bot owns one tab at a time).
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, url.scheme == "https" { webView.load(URLRequest(url: url)) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    /// Waits for the page to finish loading (at most `seconds`).
    func settle(seconds: Double = 30) async {
        try? await Task.sleep(nanoseconds: 150_000_000)
        let deadline = Date().addingTimeInterval(seconds)
        while webView.isLoading, Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
    }
}

/// The app's own browser, a pane beside the chat (experimental, off by default). Bots use it through the `webpane` tool, which
/// goes through `WebPaneService`: a bot sees and drives only its own tabs. Tabs share one saved website store, so a sign-in you
/// do here stays after a restart.
@MainActor
@Observable
final class WebPaneCenter {
    static let shared = WebPaneCenter()

    /// Switched on in Settings. Off: the tool isn't offered to bots and nothing here runs.
    var enabled: Bool = UserDefaults.standard.bool(forKey: "builtInBrowser") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "builtInBrowser")
            if enabled { startPolling() } else { stopPolling(); paneOpen = false }
        }
    }
    var paneOpen = false
    private(set) var tabs: [WebTab] = []
    var selected: String?
    /// Bumped when a tab's title or address changes, so the strip refreshes.
    private(set) var revision = 0

    private(set) var broker = BrowserBroker()
    private var dir: URL?
    private var service: WebPaneService?
    private var poller: Task<Void, Never>?
    private var inFlight: Set<String> = []
    private var configured = false
    private(set) var paths: LaunchpadPaths?
    private let adapter = WebPaneHostAdapter()

    func configure(paths: LaunchpadPaths) {
        guard !configured else { return }
        configured = true
        self.paths = paths
        broker = BrowserBroker(file: paths.launchpadData.appendingPathComponent("webpane-tabs.json"))
        dir = paths.approvalRequests.appendingPathComponent("webpane", isDirectory: true)
        let b = broker
        service = WebPaneService(broker: b, host: adapter, unrestricted: { WebPaneAccess.unrestricted }, authorize: WebPaneService.processTreeAuthorizer(broker: b, parentOf: PeerProcess.parent(of:)))
        // Tabs from an earlier run of the app are gone: the web views don't survive a restart.
        _ = broker.reconcile(liveTargets: [])
        if enabled { startPolling() }
    }

    /// The bridge folder and a secret for one run of `owner`; nil while the browser is off.
    func issue(owner: BrowserOwner, paths: LaunchpadPaths) -> (dir: String, token: String)? {
        guard enabled else { return nil }
        configure(paths: paths)
        Task { await ensureRules() }
        guard let dir else { return nil }
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("requests", isDirectory: true), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("responses", isDirectory: true), withIntermediateDirectories: true)
        return (dir.path, broker.issueToken(for: owner))
    }

    func revoke(token: String) { broker.revoke(token: token) }

    /// The run's engine process has started: the token now only works from inside it.
    func bind(token: String, rootPid: Int32) { broker.bind(token: token, rootPid: rootPid) }

    // MARK: Bridge

    private func startPolling() {
        guard poller == nil, dir != nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                self?.pump()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    private func pump() {
        guard let dir, let service else { return }
        for request in WebPaneIPC.pending(in: dir) where !inFlight.contains(request.id) {
            inFlight.insert(request.id)
            Task { [weak self] in
                let response = await service.handle(request)
                WebPaneIPC.respond(to: request, with: response, in: dir)
                self?.inFlight.remove(request.id)
            }
        }
    }

    // MARK: Tabs (the host side; `WebPaneService` has already checked who may do what)

    func tab(_ id: String) -> WebTab? { tabs.first { $0.id == id } }

    /// Blocks every request a page makes (fetch, images, forms, frames) to the app's browser-control port, however a local address is
    /// written (127.x, decimal and hex forms are normalised before matching, localhost, 0.0.0.0, [::1]). Without it a page's own script
    /// could fire plain requests at Chrome's close and activate addresses and take other bots' tabs down; reading the answer is blocked
    /// by the browser, but a request needs no answer. A name that merely resolves to this Mac (nip.io style) isn't matched here; page
    /// loads of those are caught by the address check instead.
    private(set) static var rules: WKContentRuleList?
    func ensureRules() async {
        guard Self.rules == nil else { return }
        func rule(_ filter: String) -> String { "{\"trigger\":{\"url-filter\":\"" + filter + "\"},\"action\":{\"type\":\"block\"}}" }
        let port = SharedBrowser.defaultPort
        let filters = [#"^https?://127\\.[0-9.]+:\#(port)"#, #"^https?://localhost:\#(port)"#, #"^https?://0\\.0\\.0\\.0:\#(port)"#, #"^https?://\\[::1?\\]:\#(port)"#]
        let json = "[" + filters.map(rule).joined(separator: ",") + "]"
        Self.rules = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "launchpad-no-control-port", encodedContentRuleList: json)
    }

    func openTab(url: URL?) -> WebTab {
        let tab = WebTab(id: "wk-" + UUID().uuidString.lowercased(), dataStore: .default(), rules: Self.rules)
        tab.onChange = { [weak self] in self?.revision += 1 }
        tabs.append(tab)
        selected = tab.id
        if let url { tab.load(url) }
        revision += 1
        return tab
    }

    func close(_ id: String) {
        guard let t = tab(id) else { return }
        t.webView.stopLoading()
        tabs.removeAll { $0.id == id }
        broker.forget(id)
        if selected == id { selected = tabs.last?.id }
        revision += 1
    }

    func run(_ script: String, in id: String, arguments: [String: Any] = [:]) async throws -> String {
        guard let t = tab(id) else { throw WebPaneError.gone }
        if let d = t.dialog { throw WebPaneError.dialog("\(d.kind) box: \"\(d.message)\"") }
        // `.page`, the page's own world: the default isolated one can't see the page's elements the way the scripts expect.
        let value = try await t.webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
        return (value as? String) ?? ""
    }

    func snapshot(_ id: String) async throws -> Data {
        guard let t = tab(id) else { throw WebPaneError.gone }
        let image = try await t.webView.takeSnapshot(configuration: WKSnapshotConfiguration())
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { throw WebPaneError.gone }
        return png
    }
}

enum WebPaneError: LocalizedError {
    case gone
    case dialog(String)
    case load(String)
    var errorDescription: String? {
        switch self {
        case .gone: return "That tab is closed."
        case .load(let why): return "The page didn't load: \(why)"
        case .dialog(let d): return "The page is showing a \(d). Answer it with `dialog` (kind accept or dismiss) first."
        }
    }
}

/// The bridge between `WebPaneService` (which runs anywhere) and the main-actor center.
final class WebPaneHostAdapter: WebPaneHost, @unchecked Sendable {
    func openTab(url: URL) async throws -> String {
        await WebPaneCenter.shared.ensureRules()
        let tab = await WebPaneCenter.shared.openTab(url: url)
        await tab.settle()
        // A tab that couldn't load its first page is closed again, so a failed `open` doesn't leave an orphan nobody owns.
        if let problem = await tab.loadProblem, await tab.loadFailure != nil {
            await WebPaneCenter.shared.close(tab.id)
            throw WebPaneError.load(problem)
        }
        return tab.id
    }
    func navigate(tab: String, to url: URL) async throws {
        guard let t = await WebPaneCenter.shared.tab(tab) else { throw WebPaneError.gone }
        await t.load(url)
        await t.settle()
        if let problem = await t.loadProblem { throw WebPaneError.load(problem) }
    }
    func perform(tab: String, action: String, opts: [String: String], owner: BrowserOwner) async throws -> WebPaneResponse {
        try await WebPaneCenter.shared.perform(tab: tab, action: action, opts: opts, owner: owner)
    }
    func readPage(tab: String) async throws -> String {
        let text = try await WebPaneCenter.shared.run(WebPaneScripts.read, in: tab, arguments: ["selector": "", "maxRefs": 0])
        // This browser can't do passkeys (Apple only allows them in approved browsers), so say so rather than let a bot loop on a
        // sign-in that can't finish. A word match, so it can be wrong; the bot is told to ask, not to give up.
        let lower = text.lowercased()
        if lower.contains("passkey") || lower.contains("security key") || lower.contains("webauthn") {
            return text + "\n\nNote: this sign-in may need a passkey, which the built-in browser can't use. Ask the user to press \"Open in Chrome\" in the browser panel and sign in there."
        }
        return text
    }
    func click(tab: String, ref: String) async throws -> String {
        let out = try await WebPaneCenter.shared.run(WebPaneScripts.click, in: tab, arguments: ["ref": ref])
        if let t = await WebPaneCenter.shared.tab(tab) { await t.settle(seconds: 5) }
        return out
    }
    func type(tab: String, ref: String, text: String, submit: Bool) async throws -> String {
        let out = try await WebPaneCenter.shared.run(WebPaneScripts.type, in: tab, arguments: ["ref": ref, "text": text, "submit": submit])
        if submit, let t = await WebPaneCenter.shared.tab(tab) { await t.settle(seconds: 5) }
        return out
    }
    func screenshot(tab: String) async throws -> Data { try await WebPaneCenter.shared.snapshot(tab) }
    func closeTab(_ tab: String) async { await WebPaneCenter.shared.close(tab) }
    func tabExists(_ tab: String) async -> Bool { await WebPaneCenter.shared.tab(tab) != nil }
    func info(tab: String) async -> (title: String, url: String) {
        guard let t = await WebPaneCenter.shared.tab(tab) else { return ("", "") }
        return await (t.title, t.url)
    }
}

// MARK: - Views

struct WebPaneToggle: View {
    var body: some View {
        let center = WebPaneCenter.shared
        if center.enabled {
            Button { center.paneOpen.toggle() } label: { Label("Browser", systemImage: center.paneOpen ? "globe.badge.chevron.backward" : "globe") }
                .buttonStyle(CircleButtonStyle())
                .help(center.paneOpen ? "Hide the built-in browser" : "Show the built-in browser beside the chat")
        }
    }
}

/// The pane: a tab strip (each tab says which bot owns it), an address bar, and the page.
struct WebPanePane: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""

    var body: some View {
        let center = WebPaneCenter.shared
        let _ = center.revision
        VStack(spacing: 0) {
            strip(center)
            Divider()
            HStack(spacing: 6) {
                Button { center.tab(center.selected ?? "")?.webView.goBack() } label: { Image(systemName: "chevron.left") }
                Button { center.tab(center.selected ?? "")?.webView.goForward() } label: { Image(systemName: "chevron.right") }
                TextField("Address", text: $address, prompt: Text("https://…"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { go(center) }
                Button { openInChrome(center) } label: { Label("Open in Chrome", systemImage: "arrow.up.forward.app") }
                    .labelStyle(.iconOnly)
                    .disabled(URL(string: center.tab(center.selected ?? "")?.url ?? "")?.scheme != "https")
                    .help("Open this page in Chrome (the browser the bots share). Use it for sign-ins that need a passkey, like Stripe: this browser can't use passkeys.")
            }
            .buttonStyle(.borderless)
            .padding(8)
            Divider()
            if let id = center.selected, let tab = center.tab(id) {
                WebViewHost(webView: tab.webView).id(id)
            } else {
                EmptyDetail(symbol: "globe", title: "No tabs open",
                            message: "Bots open their own tabs here. You can open one too.")
            }
        }
        .frame(width: 520)
        .background(Theme.panelSolid)
        .onChange(of: center.selected) { _, _ in address = center.tab(center.selected ?? "")?.url ?? "" }
        .onChange(of: center.revision) { _, _ in
            // Follows the page while you aren't typing in the bar.
            if let t = center.tab(center.selected ?? ""), !t.url.isEmpty, t.url != address, !t.webView.isLoading { address = t.url }
        }
    }

    private func strip(_ center: WebPaneCenter) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(center.tabs, id: \.id) { tab in
                    let owner = center.broker.owner(ofTab: tab.id)
                    let name = owner.flatMap { model.bot($0.botId)?.name } ?? "You"
                    HStack(spacing: 6) {
                        Button { center.selected = tab.id } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(tab.title.isEmpty ? (tab.url.isEmpty ? "New tab" : tab.url) : tab.title)
                                    .font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                Text(name).font(.system(size: 10)).foregroundStyle(Theme.secondary)
                            }
                            .frame(maxWidth: 130, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        Button { center.close(tab.id) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                            .buttonStyle(.plain)
                            .help("Close this tab")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7).fill(center.selected == tab.id ? Theme.accentSoft : Theme.card))
                }
                Button { _ = center.openTab(url: nil) } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("New tab")
            }
            .padding(8)
        }
    }

    private func openInChrome(_ center: WebPaneCenter) {
        guard let url = URL(string: center.tab(center.selected ?? "")?.url ?? ""), url.scheme == "https" else { return }
        let paths = model.paths
        Task {
            if await !SharedBrowserHost.shared.openForUser(url, paths: paths) {
                model.alertMessage = "Couldn't open Chrome. Is Google Chrome (or Chromium, Brave or Edge) installed?"
            }
        }
    }

    private func go(_ center: WebPaneCenter) {
        var text = address.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), url.scheme == "https" || url.scheme == "http" else { return }
        let tab = center.tab(center.selected ?? "") ?? center.openTab(url: nil)
        tab.webView.load(URLRequest(url: url))
    }
}

/// Shows one tab's web view.
private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> NSView {
        let box = NSView()
        webView.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: box.leadingAnchor), webView.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            webView.topAnchor.constraint(equalTo: box.topAnchor), webView.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Settings › the built-in browser switch.
struct WebPaneSettingsSection: View {
    var body: some View {
        let center = WebPaneCenter.shared
        Section {
            Toggle("Built-in browser", isOn: Binding(get: { center.enabled }, set: { center.enabled = $0 }))
            Toggle("Unrestricted built-in browser", isOn: Binding(get: { WebPaneAccess.unrestricted }, set: { WebPaneAccess.unrestricted = $0 }))
        } header: {
            Text("Browser (experimental)")
        } footer: {
            Text("A browser inside Launchpad that bots can drive through the Browser button, without Chrome. Each bot sees and drives only its own tabs, and sign-ins you do in it are kept between launches. It's a different engine from Chrome (Safari's), so some sites may behave differently. Off by default; the Chrome-based Browser app is unchanged.\n\nUnrestricted: bots can open files on this Mac (file: addresses) and upload any file, so a page that tricks a bot could read your key and password files. Chrome's control port stays closed either way. Switch this off to limit bots to web pages and a safer upload list.")
        }
    }
}
#endif
