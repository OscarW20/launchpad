import XCTest
@testable import LaunchpadCore

/// A pane that records what `perform` was asked.
final class RecordingPane: WebPaneHost, @unchecked Sendable {
    var performed: [(tab: String, action: String, opts: [String: String], owner: BrowserOwner)] = []
    func openTab(url: URL) async throws -> String { "wk-1" }
    func navigate(tab: String, to url: URL) async throws {}
    func readPage(tab: String) async throws -> String { "page" }
    func click(tab: String, ref: String) async throws -> String { "Clicked \(ref)." }
    func type(tab: String, ref: String, text: String, submit: Bool) async throws -> String { "Typed." }
    func screenshot(tab: String) async throws -> Data { Data() }
    func closeTab(_ tab: String) async {}
    func tabExists(_ tab: String) async -> Bool { tab == "wk-1" }
    func info(tab: String) async -> (title: String, url: String) { ("T", "https://example.com") }
    func perform(tab: String, action: String, opts: [String: String], owner: BrowserOwner) async throws -> WebPaneResponse {
        performed.append((tab, action, opts, owner))
        return .init(ok: true, text: "did \(action)")
    }
}

final class WebPaneActionTests: XCTestCase {
    let a = BrowserOwner(botId: "tester", scope: "g"), b = BrowserOwner(botId: "frontend", scope: "g")

    func make() -> (WebPaneService, BrowserBroker, RecordingPane, String, String, String) {
        let broker = BrowserBroker(), pane = RecordingPane()
        let ta = broker.issueToken(for: a), tb = broker.issueToken(for: b)
        broker.claim("wk-1", for: a)
        return (WebPaneService(broker: broker, host: pane) { broker.owner(forToken: $0) }, broker, pane, ta, tb, "wk-1")
    }
    func call(_ s: WebPaneService, _ t: String, _ action: String, tab: String? = "wk-1", ref: String? = nil, text: String? = nil, opts: [String: String]? = nil) async -> WebPaneResponse {
        await s.handle(WebPaneRequest(token: t, action: action, tab: tab, ref: ref, text: text, opts: opts))
    }

    func testEveryNewActionIsListed() {
        for name in ["evaluate", "press", "scroll", "hover", "select", "upload", "back", "forward", "reload", "wait", "dialog", "download"] {
            XCTAssertTrue(WebPaneService.actions.contains(name), name)
        }
        let props = (WebPaneTool.schema["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        for key in ["selector", "max_refs", "script", "key", "direction", "amount", "path", "kind", "timeout"] { XCTAssertNotNil(props[key], key) }
    }

    func testTheOwnersTabRunsNewActionsAndTheHostGetsTheOwner() async {
        let (s, _, pane, ta, _, _) = make()
        let r = await call(s, ta, "evaluate", opts: ["script": "return document.title"])
        XCTAssertTrue(r.ok)
        XCTAssertEqual(pane.performed.last?.action, "evaluate")
        XCTAssertEqual(pane.performed.last?.owner, a, "the host learns who is asking from the token, not from the request")
        let p = await call(s, ta, "press", opts: ["key": "Enter"])
        XCTAssertTrue(p.ok)
        let sc = await call(s, ta, "scroll", opts: ["direction": "down"])
        XCTAssertTrue(sc.ok)
        let h = await call(s, ta, "hover", ref: "e3")
        XCTAssertTrue(h.ok)
        let sel = await call(s, ta, "select", ref: "e2", text: "Large")
        XCTAssertTrue(sel.ok)
        XCTAssertEqual(pane.performed.last?.opts["ref"], "e2")
        XCTAssertEqual(pane.performed.last?.opts["text"], "Large")
        for name in ["back", "forward", "reload"] { let r = await call(s, ta, name); XCTAssertTrue(r.ok, name) }
        let w = await call(s, ta, "wait", opts: ["text": "Done", "timeout": "5"])
        XCTAssertTrue(w.ok)
        let d = await call(s, ta, "dialog", opts: ["kind": "accept"])
        XCTAssertTrue(d.ok)
    }

    func testReadWithOptionsGoesToTheHostButPlainReadDoesNot() async {
        let (s, _, pane, ta, _, _) = make()
        let plain = await call(s, ta, "read")
        XCTAssertEqual(plain.text, "page")
        XCTAssertTrue(pane.performed.isEmpty)
        let narrow = await call(s, ta, "read", opts: ["selector": "#main", "max_refs": "20"])
        XCTAssertTrue(narrow.ok)
        XCTAssertEqual(pane.performed.last?.action, "read")
        XCTAssertEqual(pane.performed.last?.opts["max_refs"], "20")
    }

    func testAnotherBotsTabIsRefusedForEveryNewAction() async {
        let (s, _, pane, _, tb, _) = make()
        for (action, opts) in [("evaluate", ["script": "return 1"]), ("press", ["key": "Enter"]), ("scroll", [:]), ("wait", ["text": "x"]),
                               ("back", [:]), ("dialog", ["kind": "accept"]), ("download", ["url": "https://example.com/a.pdf"])] as [(String, [String: String])] {
            let r = await call(s, tb, action, opts: opts)
            XCTAssertFalse(r.ok, action)
            XCTAssertEqual(r.text, WebPaneService.foreignTab, action)
        }
        XCTAssertTrue(pane.performed.isEmpty, "a foreign tab never reaches the host")
    }

    func testMissingArgumentsAreExplainedNotSent() async {
        let (s, _, pane, ta, _, _) = make()
        let cases: [(String, String?, String?, [String: String]?)] = [
            ("evaluate", nil, nil, nil), ("press", nil, nil, nil), ("hover", nil, nil, nil), ("hover", "bad", nil, nil),
            ("select", "e1", nil, nil), ("upload", "e1", nil, nil), ("wait", nil, nil, nil), ("dialog", nil, nil, ["kind": "maybe"]),
            ("download", nil, nil, nil),
        ]
        for (action, ref, text, opts) in cases {
            let r = await call(s, ta, action, ref: ref, text: text, opts: opts)
            XCTAssertFalse(r.ok, action)
        }
        XCTAssertTrue(pane.performed.isEmpty)
    }

    func testALongScriptIsRefused() async {
        let (s, _, _, ta, _, _) = make()
        let r = await call(s, ta, "evaluate", opts: ["script": String(repeating: "a", count: WebPaneService.maxScriptCharacters + 1)])
        XCTAssertFalse(r.ok)
    }

    func testUploadRefusesSecretsAndMissingFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wpa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fine = dir.appendingPathComponent("photo.png"), env = dir.appendingPathComponent(".env"), key = dir.appendingPathComponent(".ssh/id_ed25519")
        let pem = dir.appendingPathComponent("cert.pem")
        for f in [fine, env, key, pem] { try Data("x".utf8).write(to: f) }
        XCTAssertNil(WebPaneService.checkUploadPath(fine.path))
        XCTAssertNotNil(WebPaneService.checkUploadPath(env.path))
        XCTAssertNotNil(WebPaneService.checkUploadPath(key.path))
        XCTAssertNotNil(WebPaneService.checkUploadPath(pem.path))
        XCTAssertNotNil(WebPaneService.checkUploadPath(dir.path), "a folder isn't a file")
        XCTAssertNotNil(WebPaneService.checkUploadPath("relative/photo.png"))
        XCTAssertNotNil(WebPaneService.checkUploadPath(dir.appendingPathComponent("nope.png").path))
    }

    func testALockedBrowserRefusesNewActionsToo() async {
        let (s, broker, pane, ta, _, _) = make()
        broker.lockBrowser()
        let r = await call(s, ta, "evaluate", opts: ["script": "return 1"])
        XCTAssertFalse(r.ok)
        XCTAssertTrue(pane.performed.isEmpty)
    }
}
