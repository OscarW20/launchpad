#if os(macOS)
import Foundation
import AppKit
import Darwin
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

    /// When the browser became available, nil when it isn't open. For the "Browser open" indicator.
    private(set) var heldSince: Date?
    /// Bumped when the browser opens or closes, so a view can refresh.
    private(set) var changes = 0
    var isOpen: Bool { heldSince != nil && ready && Self.answers(port: port) }

    /// The browser's address once it's answering; nil while it starts (that run uses a browser of its own and logs a note).
    /// `forRun: false` (warm-up at launch) does nothing: no window appears until a bot needs one.
    func readyURL(for connector: Connector, locator: CLILocator, paths: LaunchpadPaths, forRun: Bool = true) -> String? {
        guard forRun else { return nil }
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
        if let p = process, p.isRunning { p.terminate() } else { Self.terminateListener(port: port) }
        ready = false
        heldSince = nil
        changes += 1
    }

    /// Launchpad is quitting.
    func stop() {
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        ready = false
        heldSince = nil
    }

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
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.process === p else { return }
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
        ready = true
        if heldSince == nil { heldSince = Date(); changes += 1 }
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
