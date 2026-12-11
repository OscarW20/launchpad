import XCTest
@testable import LaunchpadCore

/// A pane with no real web views: tabs are just ids with a page text each.
final class FakePane: WebPaneHost, @unchecked Sendable {
    private let lock = NSLock()
    var tabs: [String: (title: String, url: String)] = [:]
    var log: [String] = []
    var next = 0
    func openTab(url: URL) async throws -> String { lock.lock(); defer { lock.unlock() }; next += 1; let id = "wk-\(next)"; tabs[id] = ("T\(next)", url.absoluteString); log.append("open \(id)"); return id }
    func navigate(tab: String, to url: URL) async throws { lock.lock(); tabs[tab]?.url = url.absoluteString; log.append("goto \(tab)"); lock.unlock() }
    func readPage(tab: String) async throws -> String { "Title: \(tabs[tab]?.title ?? "")\n[e1] button \"Go\"" }
    func click(tab: String, ref: String) async throws -> String { ref == "e1" ? "Clicked e1." : "ERR stale: that ref is gone (the page changed). Read the page again." }
    func type(tab: String, ref: String, text: String, submit: Bool) async throws -> String { log.append("type \(tab) \(ref) \(text.count) \(submit)"); return "Typed into \(ref)." }
    func screenshot(tab: String) async throws -> Data { Data([0x89, 0x50, 0x4E, 0x47]) }
    func closeTab(_ tab: String) async { lock.lock(); tabs[tab] = nil; log.append("close \(tab)"); lock.unlock() }
    func tabExists(_ tab: String) async -> Bool { lock.lock(); defer { lock.unlock() }; return tabs[tab] != nil }
    func info(tab: String) async -> (title: String, url: String) { lock.lock(); defer { lock.unlock() }; return tabs[tab] ?? ("", "") }
}

final class WebPaneTests: XCTestCase {
    let a = BrowserOwner(botId: "tester", scope: "g"), b = BrowserOwner(botId: "frontend", scope: "g")

    func make() -> (WebPaneService, BrowserBroker, FakePane, String, String) {
        let broker = BrowserBroker(), pane = FakePane()
        let ta = broker.issueToken(for: a), tb = broker.issueToken(for: b)
        return (WebPaneService(broker: broker, host: pane) { broker.owner(forToken: $0) }, broker, pane, ta, tb)
    }
    func call(_ s: WebPaneService, _ t: String, _ action: String, tab: String? = nil, url: String? = nil, ref: String? = nil, text: String? = nil) async -> WebPaneResponse {
        await s.handle(WebPaneRequest(token: t, action: action, tab: tab, url: url, ref: ref, text: text))
    }
    func tabId(_ r: WebPaneResponse) -> String { r.text.components(separatedBy: " ")[2].trimmingCharacters(in: CharacterSet(charactersIn: ".")) }

    func testABotOpensReadsClicksTypesAndClosesItsOwnTab() async {
        let (s, _, _, ta, _) = make()
        let opened = await call(s, ta, "open", url: "https://example.com")
        XCTAssertTrue(opened.ok); let tab = tabId(opened); XCTAssertEqual(tab, "wk-1")
        let _r1 = await call(s, ta, "read", tab: tab)
        XCTAssertTrue(_r1.text.contains("[e1]"))
        let _r2 = await call(s, ta, "click", tab: tab, ref: "e1")
        XCTAssertEqual(_r2.text, "Clicked e1.")
        let _r3 = await call(s, ta, "click", tab: tab, ref: "e9")
        XCTAssertFalse(_r3.ok, "a stale ref is an error the bot can act on")
        let _r4 = await call(s, ta, "type", tab: tab, ref: "e1", text: "hi")
        XCTAssertTrue(_r4.ok)
        let _r5 = await call(s, ta, "screenshot", tab: tab)
        XCTAssertNotNil(_r5.png)
        let _r6 = await call(s, ta, "close", tab: tab)
        XCTAssertTrue(_r6.ok)
        let _r7 = await call(s, ta, "tabs")
        XCTAssertEqual(_r7.text, "You have no tabs open. Use `open` with a url.")
    }

    func testTwoBotsNeverSeeOrTouchEachOthersTabs() async {
        let (s, broker, pane, ta, tb) = make()
        let tabA = tabId(await call(s, ta, "open", url: "https://a.example")), tabB = tabId(await call(s, tb, "open", url: "https://b.example"))
        let _r8 = await call(s, ta, "tabs")
        XCTAssertFalse(_r8.text.contains(tabB))
        let _r9 = await call(s, tb, "tabs")
        XCTAssertFalse(_r9.text.contains(tabA))
        for action in ["read", "click", "type", "screenshot", "close", "goto"] {
            let r = await call(s, ta, action, tab: tabB, url: "https://x.example", ref: "e1", text: "x")
            XCTAssertFalse(r.ok, action); XCTAssertEqual(r.text, WebPaneService.foreignTab, action)
        }
        XCTAssertTrue(broker.isOwned(tabB, by: b)); XCTAssertNotNil(pane.tabs[tabB], "and it's still open")
        XCTAssertEqual(pane.log.filter { $0.hasPrefix("type") || $0.hasPrefix("close") }, [], "nothing reached the pane")
    }

    func testUnknownTokenLockAndPins() async {
        let (s, broker, _, ta, _) = make()
        let _r10 = await call(s, "bogus", "tabs")
        XCTAssertFalse(_r10.ok)
        let tab = tabId(await call(s, ta, "open", url: "https://example.com"))
        broker.lockBrowser()
        let locked = await call(s, ta, "read", tab: tab)
        XCTAssertFalse(locked.ok); XCTAssertTrue(locked.text.contains("signing in"))
        broker.unlockBrowser(); broker.setPinned(tab, true)
        let _r11 = await call(s, ta, "close", tab: tab)
        XCTAssertEqual(_r11.text, CDPFilter.pinnedMessage)
        let _r12 = await call(s, ta, "read", tab: tab)
        XCTAssertTrue(_r12.ok, "a pinned tab still works for its bot")
    }

    func testAddressesMustBeWebPagesNotFilesScriptsOrTheBrowserControlPort() {
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "about:blank", "ftp://x.example", "", "not a url",
                    "http://127.0.0.1:\(SharedBrowser.defaultPort)/json/list", "http://localhost:\(SharedBrowser.defaultPort)/"] {
            XCTAssertNotNil(WebPaneService.checkURL(bad).problem, bad)
        }
        for good in ["https://example.com", "http://localhost:3000/app", "https://a.b/c?d=e#f"] { XCTAssertNotNil(WebPaneService.checkURL(good).url, good) }
    }

    func testLimitsOnTabsRefsAndTypedText() async {
        let (s, _, _, ta, _) = make()
        var last = ""
        for _ in 0..<WebPaneService.maxTabsPerOwner { last = tabId(await call(s, ta, "open", url: "https://x.example")) }
        let _r13 = await call(s, ta, "open", url: "https://x.example")
        XCTAssertFalse(_r13.ok, "tab cap")
        for badRef in ["", "12", "e", "e1x", "e123456789", "../e1"] {
            let r = await call(s, ta, "click", tab: last, ref: badRef)
            XCTAssertFalse(r.ok, badRef)
        }
        let _r15 = await call(s, ta, "type", tab: last, ref: "e1", text: String(repeating: "x", count: WebPaneService.maxTypedCharacters + 1))
        XCTAssertFalse(_r15.ok)
        let _r16 = await call(s, ta, "frobnicate", tab: last)
        XCTAssertFalse(_r16.ok)
    }

    func testATabClosedByYouIsForgottenAndRefused() async {
        let (s, broker, pane, ta, _) = make()
        let tab = tabId(await call(s, ta, "open", url: "https://example.com"))
        pane.tabs[tab] = nil     // you closed it in the pane
        let _r17 = await call(s, ta, "read", tab: tab)
        XCTAssertEqual(_r17.text, WebPaneService.foreignTab)
        XCTAssertNil(broker.owner(ofTab: tab))
    }

    // MARK: Bridge and tool

    func testTheBridgeCarriesARequestToTheAppAndTheAnswerBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (s, _, _, ta, _) = make()
        let server = Task.detached {
            for _ in 0..<200 {
                for r in WebPaneIPC.pending(in: dir) { WebPaneIPC.respond(to: r, with: await s.handle(r), in: dir) }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        defer { server.cancel() }
        let out = await Task.detached { WebPaneTool.call(["action": "open", "url": "https://example.com"], dir: dir, token: ta, timeout: 10) }.value
        XCTAssertFalse(out.isError, "\(out.content)")
        XCTAssertTrue((out.content[0]["text"] as? String ?? "").contains("Opened tab wk-1"))
        let shot = await Task.detached { WebPaneTool.call(["action": "screenshot", "tab": "wk-1"], dir: dir, token: ta, timeout: 10) }.value
        XCTAssertEqual(shot.content.last?["type"] as? String, "image")
        XCTAssertTrue(WebPaneIPC.pending(in: dir).isEmpty, "files are cleaned up")
    }

    func testNoAnswerIsAPlainTimeoutNotAHang() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var t = Date(timeIntervalSince1970: 0)
        let r = WebPaneIPC.submit(WebPaneRequest(token: "t", action: "tabs"), in: dir, timeout: 5, sleep: { t = t.addingTimeInterval($0) }, now: { t })
        XCTAssertFalse(r.ok); XCTAssertTrue(r.text.contains("didn't answer"))
    }

    func testTheToolIsOffUnlessSwitchedOnAndNeverListedByDefault() throws {
        XCTAssertFalse(ChatToolsConfig().webPane)
        XCTAssertFalse(ChatToolsServer.tools(simulator: false).contains { ($0["name"] as? String) == "webpane" })
        XCTAssertTrue(ChatToolsServer.tools(simulator: false, webPane: true).contains { ($0["name"] as? String) == "webpane" })
        let cfg = ChatToolsConfig(webPaneDir: "/d", webPaneToken: "tok")
        XCTAssertTrue(cfg.webPane)
        XCTAssertEqual(ChatToolsConfig.from(arguments: cfg.arguments, environment: [:]).webPaneToken, "tok")
        let off = ChatToolsServer(config: ChatToolsConfig())
        let res = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(off.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"webpane","arguments":{"action":"tabs"}}}"#)).utf8)) as? [String: Any])
        XCTAssertEqual((res["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testScriptsAreSelfContainedAndUseNoLaunchpadSecrets() {
        for js in [WebPaneScripts.read, WebPaneScripts.click, WebPaneScripts.type] {
            XCTAssertFalse(js.contains("fetch(") || js.contains("XMLHttpRequest") || js.contains("WebSocket"), "scripts never send anything out")
        }
        XCTAssertTrue(WebPaneScripts.read.contains("password field"), "password values are never read out")
    }

    // MARK: Process-tree check on the bridge

    func testTheBridgeOnlyAnswersARunsOwnProcessTree() async {
        let broker = BrowserBroker(), pane = FakePane()
        let parents: [Int32: Int32] = [102: 101, 101: 100, 100: 50, 200: 50]       // 100 = this run's engine, 200 = another bot's run
        let service = WebPaneService(broker: broker, host: pane, authorize: WebPaneService.processTreeAuthorizer(broker: broker, parentOf: { parents[$0] }))
        let token = broker.issueToken(for: a)
        func ask(pid: Int32?) async -> WebPaneResponse { await service.handle(WebPaneRequest(token: token, action: "tabs", pid: pid)) }
        let early = await ask(pid: 102)
        XCTAssertFalse(early.ok, "not bound to a process yet")
        broker.bind(token: token, rootPid: 100)
        let inside = await ask(pid: 102), engine = await ask(pid: 100)
        XCTAssertTrue(inside.ok); XCTAssertTrue(engine.ok)
        let other = await ask(pid: 200), none = await ask(pid: nil), stranger = await ask(pid: 999)
        XCTAssertFalse(other.ok, "a copied token used from another bot's processes"); XCTAssertFalse(none.ok); XCTAssertFalse(stranger.ok)
    }

    func testTheToolReportsItsOwnProcessIdAndTheRunCarriesThePaneToken() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var t = Date(timeIntervalSince1970: 0)
        _ = WebPaneIPC.submit(WebPaneRequest(token: "t", action: "tabs"), in: dir, timeout: 1, sleep: { t = t.addingTimeInterval($0) }, now: { t })
        var seen: WebPaneRequest?
        let server = DispatchQueue.global()
        let done = expectation(description: "answered")
        server.async {
            for _ in 0..<100 { if let r = WebPaneIPC.pending(in: dir).first { seen = r; WebPaneIPC.respond(to: r, with: .init(ok: true, text: "ok"), in: dir); break }; Thread.sleep(forTimeInterval: 0.02) }
            done.fulfill()
        }
        _ = WebPaneTool.call(["action": "tabs"], dir: dir, token: "tok", timeout: 5)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(seen?.pid, ProcessInfo.processInfo.processIdentifier)
        var o = RunOptions(); o.paneToken = "pane"
        XCTAssertEqual(EngineCommand.invocation(for: Bot(id: "b", name: "B"), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil, options: o).paneToken, "pane")
    }
}

final class WebPaneReadCapTests: XCTestCase {
    func testAReadListsAtMostEightyControlsUnlessAskedForMore() {
        XCTAssertEqual(WebPaneScripts.effectiveMaxRefs(-1), 80)
        XCTAssertEqual(WebPaneScripts.effectiveMaxRefs(0), 0, "0 still means all")
        XCTAssertEqual(WebPaneScripts.effectiveMaxRefs(300), 300)
        XCTAssertTrue(WebPaneScripts.read.contains("const MAX = 12000"))
    }
}
