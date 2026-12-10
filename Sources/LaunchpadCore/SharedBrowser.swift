import Foundation

/// One long-lived browser for all bots, owned by the app.
///
/// Launchpad starts Chrome itself (visible, saved profile, local debugging port) and every bot's Playwright server only
/// *attaches* to it (`--cdp-endpoint`). An attached browser is never closed by a Playwright session, so a reply ending, a steer,
/// a compaction or another bot starting/finishing can't close it. It closes only on Close, quitting Chrome, or quitting Launchpad.
public enum SharedBrowser {
    /// Chrome's debugging port. Deliberately one of the ports Chrome itself refuses to load pages from (its "unsafe ports": the IRC
    /// range 6665-6669), so a bot can't make a tab read `http://127.0.0.1:6666/json/list` to list or close every bot's tabs; the
    /// navigation fails with `net::ERR_UNSAFE_PORT`. Bots' sandboxes also refuse connections to it (`BotSandbox`), so the only way in
    /// is the app's proxy. Checked against real Chrome: the same page loaded on 9333 and was refused on 6666.
    public static let defaultPort = 6666

    public static func isBrowser(_ c: Connector) -> Bool {
        c.kind == .stdio && c.args.contains { $0.hasPrefix("@playwright/mcp") }
    }

    public static func endpoint(port: Int) -> String { "http://127.0.0.1:\(port)" }

    public static let chromePaths = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ]

    public static func chromeArguments(port: Int, profileDir: String) -> [String] {
        ["--remote-debugging-port=\(port)", "--remote-debugging-address=127.0.0.1", "--user-data-dir=\(profileDir)",
         "--no-first-run", "--no-default-browser-check", "about:blank"]
    }

    public static let runWaitSeconds: Double = 20
    public static let pollSeconds: Double = 0.5
    public static func polls(seconds: Double) -> Int { max(1, Int((seconds / pollSeconds).rounded(.up))) }

    public static func fallbackNote(bot: String, waitedSeconds: Double) -> String {
        "Shared browser not ready after \(Int(waitedSeconds))s: \(bot)'s reply uses a browser of its own, so sign-ins in it end with the reply."
    }

    static let ownBrowserFlags: Set<String> = ["--isolated", "--no-sandbox", "--shared-browser-context", "--headless", "--extension"]
    static let ownBrowserValueFlags: Set<String> = ["--port", "--host", "--user-data-dir", "--cdp-endpoint", "--browser", "--executable-path", "--storage-state"]

    public static func attachArguments(from c: Connector, endpoint: String) -> [String] {
        var out: [String] = []
        var skipNext = false
        for a in c.args {
            if skipNext { skipNext = false; continue }
            if ownBrowserValueFlags.contains(a) { skipNext = true; continue }
            if a.hasPrefix("--cdp-endpoint=") || a.hasPrefix("--user-data-dir=") || a.hasPrefix("--port=") { continue }
            if ownBrowserFlags.contains(a) { continue }
            out.append(a)
        }
        return out + ["--cdp-endpoint", endpoint]
    }

    public static func pointed(_ connectors: [Connector], at endpoint: String) -> [Connector] {
        connectors.map { c in
            guard isBrowser(c) else { return c }
            var attached = c
            attached.args = attachArguments(from: c, endpoint: endpoint)
            return attached
        }
    }

    public static func isDebuggerAnswer(_ body: String) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] else { return false }
        return obj["webSocketDebuggerUrl"] is String
    }
}
