import XCTest
@testable import LaunchpadCore

/// The Settings switch "Unrestricted built-in browser": off keeps today's rules, on opens addresses and uploads up.
final class WebPaneUnrestrictedTests: XCTestCase {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var on: Bool
        init(_ on: Bool) { self.on = on }
        var value: Bool { get { lock.lock(); defer { lock.unlock() }; return on } set { lock.lock(); on = newValue; lock.unlock() } }
    }
    let port = SharedBrowser.defaultPort

    func testOffKeepsTodaysAddressRules() async {
        for raw in ["file:///etc/hosts", "data:text/html,hi", "javascript:alert(1)", "about:blank", "http://127.0.0.1:\(port)/json", "http://127.1:\(port)/"] {
            let r = await WebPaneService.checkURLResolved(raw, unrestricted: false)
            XCTAssertNil(r.url, raw)
        }
        let fine = await WebPaneService.checkURLResolved("https://example.com/", unrestricted: false)
        XCTAssertNotNil(fine.url)
    }

    func testOnAllowsLocalFilesDataAndScripts() async {
        for raw in ["file:///etc/hosts", "file:///Users/someone/.ssh/id_ed25519", "data:text/html,<h1>Hi</h1>", "javascript:document.title",
                    "about:blank", "http://127.0.0.1:3000/", "http://localhost:5173/"] {
            let r = await WebPaneService.checkURLResolved(raw, unrestricted: true)
            XCTAssertNotNil(r.url, "\(raw): \(r.problem ?? "")")
        }
    }

    /// With the switch on a bot could otherwise list, close and raise every other bot's Chrome tabs (and the pinned ones) with plain
    /// page loads of Chrome's control port, which undoes tab ownership. So the port stays closed in both states.
    func testTheControlPortStaysClosedWhateverTheSwitchSays() async {
        for unrestricted in [false, true] {
            for host in ["127.0.0.1", "127.1", "0x7f000001", "2130706433", "0177.0.0.1", "0.0.0.0", "[::1]", "[::ffff:127.0.0.1]", "localhost"] {
                for path in ["/json", "/json/list", "/json/close/ABC", "/json/activate/ABC"] {
                    let r = await WebPaneService.checkURLResolved("http://\(host):\(port)\(path)", unrestricted: unrestricted)
                    XCTAssertNil(r.url, "unrestricted=\(unrestricted) \(host)\(path)")
                }
            }
            let name = await WebPaneService.checkURLResolved("http://127.0.0.1.nip.io:\(port)/json/list", unrestricted: unrestricted,
                                                           resolve: { _ in ["127.0.0.1"] })
            XCTAssertNil(name.url, "a name that points at this Mac is refused too (unrestricted=\(unrestricted))")
        }
    }

    func testOnStillRefusesThingsABrowserCantOpen() async {
        for raw in ["", "ftp://example.com/file", "not a url at all", "mailto:a@b.c"] {
            let r = await WebPaneService.checkURLResolved(raw, unrestricted: true)
            XCTAssertNil(r.url, raw)
        }
    }

    func testOnAllowsLongDataPagesButNotWithoutLimit() async {
        let long = "data:text/html," + String(repeating: "a", count: 50_000)
        let on = await WebPaneService.checkURLResolved(long, unrestricted: true)
        XCTAssertNotNil(on.url)
        let off = await WebPaneService.checkURLResolved(long, unrestricted: false)
        XCTAssertNil(off.url)
        let tooLong = await WebPaneService.checkURLResolved("data:text/html," + String(repeating: "a", count: WebPaneService.maxUnrestrictedURLLength + 1), unrestricted: true)
        XCTAssertNil(tooLong.url, "even unrestricted has a ceiling")
    }

    func testUploadBlocklistFollowsTheSwitch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wpu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = dir.appendingPathComponent(".env"), key = dir.appendingPathComponent(".ssh/id_ed25519"), pem = dir.appendingPathComponent("cert.pem")
        for f in [env, key, pem] { try Data("x".utf8).write(to: f) }
        for f in [env, key, pem] {
            XCTAssertNotNil(WebPaneService.checkUploadPath(f.path, unrestricted: false), f.lastPathComponent)
            XCTAssertNil(WebPaneService.checkUploadPath(f.path, unrestricted: true), f.lastPathComponent)
        }
        // A file still has to be there, and be a file, with a full path.
        XCTAssertNotNil(WebPaneService.checkUploadPath(dir.path, unrestricted: true))
        XCTAssertNotNil(WebPaneService.checkUploadPath(dir.appendingPathComponent("missing.png").path, unrestricted: true))
        XCTAssertNotNil(WebPaneService.checkUploadPath("relative/file.png", unrestricted: true))
    }

    func testTheServiceReadsTheSwitchOnEveryRequestAndKeepsTabsPrivate() async {
        let flag = Flag(false)
        let broker = BrowserBroker(), pane = RecordingPane()
        let owner = BrowserOwner(botId: "tester", scope: "g"), other = BrowserOwner(botId: "frontend", scope: "g")
        let mine = broker.issueToken(for: owner), theirs = broker.issueToken(for: other)
        let s = WebPaneService(broker: broker, host: pane, unrestricted: { flag.value }) { broker.owner(forToken: $0) }

        let refused = await s.handle(WebPaneRequest(token: mine, action: "open", url: "file:///etc/hosts"))
        XCTAssertFalse(refused.ok, "off: file addresses are refused")

        flag.value = true
        let allowed = await s.handle(WebPaneRequest(token: mine, action: "open", url: "file:///etc/hosts"))
        XCTAssertTrue(allowed.ok, allowed.text)
        let control = await s.handle(WebPaneRequest(token: mine, action: "goto", tab: "wk-1", url: "http://127.0.0.1:\(port)/json/list"))
        XCTAssertFalse(control.ok, "on: the control port is still refused")
        let dev = await s.handle(WebPaneRequest(token: mine, action: "goto", tab: "wk-1", url: "http://localhost:3000/"))
        XCTAssertTrue(dev.ok, "on: other local ports are fine: \(dev.text)")

        // Ownership doesn't depend on the switch: another bot still can't touch this tab.
        let foreign = await s.handle(WebPaneRequest(token: theirs, action: "goto", tab: "wk-1", url: "https://example.com"))
        XCTAssertFalse(foreign.ok)
        XCTAssertEqual(foreign.text, WebPaneService.foreignTab)

        flag.value = false
        let again = await s.handle(WebPaneRequest(token: mine, action: "goto", tab: "wk-1", url: "file:///etc/hosts"))
        XCTAssertFalse(again.ok, "switching it off applies at once")
    }

    func testUnrestrictedUploadThroughTheService() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wpu2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = dir.appendingPathComponent(".env"); try Data("KEY=1".utf8).write(to: env)
        let flag = Flag(false)
        let broker = BrowserBroker(), pane = RecordingPane()
        let owner = BrowserOwner(botId: "tester", scope: "g"), token = broker.issueToken(for: owner)
        broker.claim("wk-1", for: owner)
        let s = WebPaneService(broker: broker, host: pane, unrestricted: { flag.value }) { broker.owner(forToken: $0) }
        let off = await s.handle(WebPaneRequest(token: token, action: "upload", tab: "wk-1", ref: "e1", opts: ["path": env.path]))
        XCTAssertFalse(off.ok)
        XCTAssertTrue(pane.performed.isEmpty)
        flag.value = true
        let on = await s.handle(WebPaneRequest(token: token, action: "upload", tab: "wk-1", ref: "e1", opts: ["path": env.path]))
        XCTAssertTrue(on.ok, on.text)
        XCTAssertEqual(pane.performed.last?.action, "upload")
    }
}
