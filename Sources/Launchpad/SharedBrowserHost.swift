#if os(macOS)
import Foundation
import AppKit
import Darwin
import os
import LaunchpadCore

/// Owns the browser every bot uses (see SharedBrowser): Chrome, started by the app with a saved profile and a local debugging
/// port. Bots only attach to it, so a reply ending, a steer or another bot starting never closes it. It closes when you press
/// Close, quit Chrome, or quit Launchpad. Sign-ins live in the profile, so they survive a restart too.
@MainActor
final class SharedBrowserHost {
    static let shared = SharedBrowserHost()

    private var process: Process?
    private var ready = false
    private var starting = false
    private var quitObserver: NSObjectProtocol?
    private let port = SharedBrowser.defaultPort

    /// Who owns which tab (saved in Launchpad's data folder, which bots can't write), and the proxy bots connect through.
    private(set) var broker = BrowserBroker()
    private var proxy: BrowserProxy?
    private var configured = false

    /// Opens the tab ledger in Launchpad's data folder. Safe to call again.
    func configure(paths: LaunchpadPaths) {
        guard !configured else { return }
        configured = true
        broker = BrowserBroker(file: paths.launchpadData.appendingPathComponent("browser-tabs.json"))
        broker.sharedTabs = Self.sharedTabs
    }

    /// Settings › Browser › "Shared tabs". On (the default): every bot can see and use every tab in the app's Chrome. Applies at once.
    static var sharedTabs: Bool {
        get { UserDefaults.standard.object(forKey: "browserSharedTabs") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "browserSharedTabs")
            SharedBrowserHost.shared.broker.sharedTabs = newValue
        }
    }

    /// A fresh secret address for one run of `owner`, through the proxy (so it sees only its own tabs). Nil if the browser or
    /// the proxy isn't up.
    func issue(owner: BrowserOwner) -> (endpoint: String, token: String)? {
        guard ready else { return nil }
        if proxy == nil {
            let host = self
            let p = BrowserProxy(broker: broker) { await host.chromeBrowserURL() }
            guard p.start() != nil else { return nil }
            proxy = p
        }
        let token = broker.issueToken(for: owner)
        guard let url = proxy?.endpoint(token: token) else { broker.revoke(token: token); return nil }
        return (url, token)
    }

    func revoke(token: String) { broker.revoke(token: token) }

    /// Chrome's browser-level debugger address (what the proxy forwards to).
    func chromeBrowserURL() async -> URL? {
        guard let url = URL(string: SharedBrowser.endpoint(port: port) + "/json/version") else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ws = obj["webSocketDebuggerUrl"] as? String else { return nil }
        return URL(string: ws)
    }

    /// The tabs the bots have open, after dropping any you closed in Chrome yourself.
    func openTabs() async -> [BrowserTab] {
        if let live = await liveTargets() { _ = broker.reconcile(liveTargets: live) }
        return broker.tabs()
    }

    private func liveTargets() async -> Set<String>? {
        guard let url = URL(string: SharedBrowser.endpoint(port: port) + "/json/list") else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return Set(list.filter { $0["type"] as? String == "page" }.compactMap { $0["id"] as? String })
    }

    /// Closes one tab in Chrome and forgets it.
    func closeTab(_ targetId: String) async {
        if let url = URL(string: SharedBrowser.endpoint(port: port) + "/json/close/" + targetId) { _ = try? await URLSession.shared.data(from: url) }
        broker.forget(targetId)
        changes += 1
    }

    /// Hides a tab from every bot; the tab stays open for you.
    /// Opens `url` in the shared Chrome as a tab of your own (no bot owns it), starting Chrome if needed, and brings it forward.
    /// For sign-ins that need a passkey, which the built-in browser can't do. Returns false if Chrome isn't available.
    func openForUser(_ url: URL, paths: LaunchpadPaths) async -> Bool {
        configure(paths: paths)
        if !(ready && Self.answers(port: port)) {
            ready = false
            start(paths: paths)
            for _ in 0..<SharedBrowser.polls(seconds: 30) {
                if ready, Self.answers(port: port) { break }
                if !starting && !ready { return false }
                try? await Task.sleep(nanoseconds: UInt64(SharedBrowser.pollSeconds * 1_000_000_000))
            }
        }
        guard ready, let endpoint = URL(string: SharedBrowser.endpoint(port: port) + "/json/new?" + url.absoluteString) else { return false }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "PUT"
        req.timeoutInterval = 5
        guard let (_, response) = try? await URLSession.shared.data(for: req), (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first?.activate()
        return true
    }

    func release(_ targetId: String) { broker.forget(targetId); changes += 1 }

    func bringToFront(_ targetId: String) async {
        if let url = URL(string: SharedBrowser.endpoint(port: port) + "/json/activate/" + targetId) { _ = try? await URLSession.shared.data(from: url) }
        await MainActor.run { _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first?.activate() }
    }

    /// When the browser became available, nil when it isn't open. For the "Browser open" indicator.
    private(set) var heldSince: Date?
    /// Bumped when the browser opens or closes, so a view can refresh.
    private(set) var changes = 0
    var isOpen: Bool { heldSince != nil && ready && Self.answers(port: port) }

    /// The browser's address once it's answering; nil while it starts (that run uses a browser of its own and logs a note).
    /// `forRun: false` (warm-up at launch) does nothing: no window appears until a bot needs one.
    func readyURL(for connector: Connector, locator: CLILocator, paths: LaunchpadPaths, forRun: Bool = true) -> String? {
        configure(paths: paths)
        guard forRun else {
            // At launch: if Chrome is still running from before (an update or relaunch leaves it alone), pick it up so the app knows
            // it's open. Nothing is started.
            if !ready, Self.answers(port: port) { adopt() }
            return nil
        }
        if ready, Self.answers(port: port) { return SharedBrowser.endpoint(port: port) }
        ready = false
        start(paths: paths)
        return nil
    }

    /// Starts the browser if needed and waits until it answers.
    func waitUntilReady(for connector: Connector, locator: CLILocator, paths: LaunchpadPaths,
                        seconds: Double = 60, forRun: Bool = true) async -> String? {
        if let url = readyURL(for: connector, locator: locator, paths: paths, forRun: forRun) { return url }
        for _ in 0..<SharedBrowser.polls(seconds: seconds) {
            try? await Task.sleep(nanoseconds: UInt64(SharedBrowser.pollSeconds * 1_000_000_000))
            if ready, Self.answers(port: port) { return SharedBrowser.endpoint(port: port) }
            if !starting && !ready { return nil }          // no Chrome, or it quit while starting
        }
        return nil
    }

    /// You pressed Close: shuts the browser (a sign-in that wasn't saved in the profile is lost). The next bot that needs it
    /// opens it again.
    func closeBrowser() async {
        closingOnPurpose = true
        Self.log.notice("Browser closed on purpose (Close pressed)")
        if let p = process, p.isRunning { p.terminate() } else { Self.terminateListener(port: port) }
        unexpectedExit = nil
        ready = false
        heldSince = nil
        changes += 1
    }

    /// Launchpad is quitting (an update, a relaunch, or you quit it). Chrome is left running: it is yours too, and a sign-in you're in
    /// the middle of (a login that only lasts the session, a code on its way) is lost the moment Chrome quits. The next launch finds it
    /// on its port and carries on. Only the Close button, or quitting Chrome yourself, ends it.
    func stop() {
        Self.log.notice("Launchpad quitting: leaving Chrome running")
        proxy?.stop()
        proxy = nil
        process?.terminationHandler = nil
        process = nil
        ready = false
        heldSince = nil
    }

    private static let log = Logger(subsystem: "Launchpad", category: "browser")
    /// Set when Chrome ended and you hadn't pressed Close: for the Browsers panel. Cleared when it's open again.
    private(set) var unexpectedExit: String?
    private var closingOnPurpose = false

    private func start(paths: LaunchpadPaths) {
        guard !starting else { return }
        // Already there (the app crashed and restarted, or you opened it): use it, don't start a second one.
        if Self.answers(port: port) { adopt(); return }
        guard let exe = SharedBrowser.chromePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        starting = true
        let profile = paths.root.appendingPathComponent(".launchpad/browser-profile", isDirectory: true)
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = SharedBrowser.chromeArguments(port: port, profileDir: profile.path)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] ended in
            let reason = ended.terminationReason == .uncaughtSignal ? "killed by signal \(ended.terminationStatus)" : "exited with code \(ended.terminationStatus)"
            Task { @MainActor in
                guard let self, self.process === p else { return }
                let onPurpose = self.closingOnPurpose
                self.closingOnPurpose = false
                if onPurpose {
                    Self.log.notice("Chrome ended after Close: \(reason, privacy: .public)")
                } else {
                    // Nothing in the app ends Chrome except Close: this was you quitting it, a crash, or macOS.
                    Self.log.error("Chrome ended on its own: \(reason, privacy: .public)")
                    self.unexpectedExit = "The browser closed on its own (\(reason)). Anything not saved in its profile, like a login that only lasts the session, is gone. The next bot that needs it opens it again."
                }
                self.process = nil
                self.ready = false
                self.starting = false
                self.heldSince = nil
                self.changes += 1
            }
        }
        do { try p.run() } catch { starting = false; return }
        process = p
        if quitObserver == nil {
            quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                  object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SharedBrowserHost.shared.stop() }
            }
        }
        Task { @MainActor in
            for _ in 0..<SharedBrowser.polls(seconds: 30) {
                if await Self.debuggerAnswers(port: self.port) { self.adopt(); break }
                try? await Task.sleep(nanoseconds: UInt64(SharedBrowser.pollSeconds * 1_000_000_000))
                if self.process !== p { break }
            }
            self.starting = false
        }
    }

    private func adopt() {
        unexpectedExit = nil
        ready = true
        if heldSince == nil { heldSince = Date(); changes += 1 }
        // Chrome (re)connected: tabs that were closed while the app wasn't watching stop being listed.
        Task { @MainActor in _ = await self.openTabs() }
    }

    /// Does Chrome's debugging port answer (`/json/version` with a debugger address)?
    private static func debuggerAnswers(port: Int) async -> Bool {
        guard let url = URL(string: SharedBrowser.endpoint(port: port) + "/json/version") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return SharedBrowser.isDebuggerAnswer(String(decoding: data, as: UTF8.self))
    }

    /// Is something listening on 127.0.0.1:port?
    private static func answers(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// Closes a browser the app didn't start itself (adopted after a restart): ends whatever listens on our port only.
    private static func terminateListener(port: Int) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-ti", "tcp:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        for pid in out.split(whereSeparator: \.isNewline).compactMap({ Int32($0) }) { kill(pid, SIGTERM) }
    }
}
#endif
