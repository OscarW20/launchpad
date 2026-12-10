import XCTest
@testable import LaunchpadCore

final class BrowserBrokerTests: XCTestCase {
    let a = BrowserOwner(botId: "tester", scope: "g1")
    let b = BrowserOwner(botId: "frontend", scope: "g1")

    func testATabBelongsToItsFirstOwnerOnly() {
        let broker = BrowserBroker()
        XCTAssertTrue(broker.claim("T1", for: a))
        XCTAssertFalse(broker.claim("T1", for: b), "a claimed tab can't be taken")
        XCTAssertTrue(broker.isOwned("T1", by: a)); XCTAssertFalse(broker.isOwned("T1", by: b))
        XCTAssertEqual(broker.tabs(of: a).map(\.targetId), ["T1"]); XCTAssertTrue(broker.tabs(of: b).isEmpty)
    }

    func testTheSameBotOnTwoProjectsHasTwoTabSets() {
        let broker = BrowserBroker()
        let p1 = BrowserOwner(botId: "tester", scope: "projA"), p2 = BrowserOwner(botId: "tester", scope: "projB")
        broker.claim("T1", for: p1)
        XCTAssertFalse(broker.isOwned("T1", by: p2))
        XCTAssertNotEqual(p1.id, p2.id)
    }

    func testTokensAreSecretPerRunAndEndWithTheRun() {
        let broker = BrowserBroker()
        let t1 = broker.issueToken(for: a), t2 = broker.issueToken(for: a)
        XCTAssertNotEqual(t1, t2); XCTAssertGreaterThan(t1.count, 30)
        XCTAssertEqual(broker.owner(forToken: t1), a)
        XCTAssertNil(broker.owner(forToken: a.id), "an owner name is not a token")
        broker.revoke(token: t1)
        XCTAssertNil(broker.owner(forToken: t1)); XCTAssertEqual(broker.owner(forToken: t2), a)
        broker.claim("T1", for: a)
        XCTAssertTrue(broker.isOwned("T1", by: a), "tabs outlive the run")
    }

    func testACopiedTokenOnlyWorksInsideTheRunsOwnProcessTree() {
        let broker = BrowserBroker()
        // 100 = the run's engine; 101 = its node; 102 = the Playwright server; 200 = another bot's run; 300 = some other program.
        let parents: [Int32: Int32] = [102: 101, 101: 100, 100: 50, 200: 50, 300: 1]
        let parentOf: (Int32) -> Int32? = { parents[$0] }
        let token = broker.issueToken(for: a)
        XCTAssertNil(broker.owner(forToken: token, peerPid: 102, parentOf: parentOf), "not bound yet: refused")
        broker.bind(token: token, rootPid: 100)
        XCTAssertEqual(broker.owner(forToken: token, peerPid: 102, parentOf: parentOf), a)
        XCTAssertEqual(broker.owner(forToken: token, peerPid: 100, parentOf: parentOf), a, "the engine itself")
        XCTAssertNil(broker.owner(forToken: token, peerPid: 200, parentOf: parentOf), "another bot that read the token")
        XCTAssertNil(broker.owner(forToken: token, peerPid: 300, parentOf: parentOf))
        XCTAssertNil(broker.owner(forToken: token, peerPid: nil, parentOf: parentOf), "unknown peer fails closed")
        XCTAssertNil(broker.owner(forToken: "guess", peerPid: 102, parentOf: parentOf))
        XCTAssertNil(broker.owner(forToken: token, peerPid: 999, parentOf: { _ in nil }))
        broker.revoke(token: token)
        XCTAssertNil(broker.owner(forToken: token, peerPid: 102, parentOf: parentOf))
    }

    func testCheckSaysWhyAConnectionIsRefused() {
        let broker = BrowserBroker()
        let parentOf: (Int32) -> Int32? = { $0 == 102 ? 100 : 50 }
        XCTAssertEqual(broker.check(token: "nope", peerPid: 102, parentOf: parentOf), .unknownToken)
        let t = broker.issueToken(for: a)
        XCTAssertEqual(broker.check(token: t, peerPid: 102, parentOf: parentOf), .notBoundYet, "a connection that beats the bind is retried, not refused for good")
        broker.bind(token: t, rootPid: 100)
        XCTAssertEqual(broker.check(token: t, peerPid: 102, parentOf: parentOf), .owner(a))
        XCTAssertEqual(broker.check(token: t, peerPid: 7, parentOf: parentOf), .outsideRun)
        XCTAssertEqual(broker.check(token: t, peerPid: nil, parentOf: parentOf), .peerUnknown(a))
        XCTAssertNil(broker.owner(forToken: t, peerPid: nil, parentOf: parentOf), "the strict form still fails closed")
        for c in [BrowserBroker.TokenCheck.unknownToken, .notBoundYet, .outsideRun] { XCTAssertFalse(c.reason.contains(t)) }
    }

    func testAParentLoopCantHangTheCheck() {
        let broker = BrowserBroker()
        let t = broker.issueToken(for: a); broker.bind(token: t, rootPid: 100)
        XCTAssertNil(broker.owner(forToken: t, peerPid: 5, parentOf: { $0 == 5 ? 6 : 5 }))
    }

    func testOwnershipSurvivesAnAppRestartAndReconcileDropsDeadTabs() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tabs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = BrowserBroker(file: file)
        first.claim("T1", for: a, title: "x", url: "https://x"); first.claim("T2", for: b)
        let second = BrowserBroker(file: file)
        XCTAssertTrue(second.isOwned("T1", by: a)); XCTAssertTrue(second.isOwned("T2", by: b))
        XCTAssertEqual(second.tabs(of: a).first?.title, "x")
        let gone = second.reconcile(liveTargets: ["T1"])
        XCTAssertEqual(gone.map(\.targetId), ["T2"])
        XCTAssertNil(BrowserBroker(file: file).owner(ofTab: "T2"), "the drop is saved")
    }

    func testReleaseHidesATabFromEveryBot() {
        let broker = BrowserBroker()
        broker.claim("T1", for: a); broker.forget("T1")
        XCTAssertNil(broker.owner(ofTab: "T1"))
    }

    func testPinnedTabsSurviveAndOldLedgersStillLoad() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pin-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = BrowserBroker(file: file)
        first.claim("T1", for: a); first.claim("T2", for: a)
        first.setPinned("T1", true)
        XCTAssertTrue(BrowserBroker(file: file).isPinned("T1")); XCTAssertFalse(BrowserBroker(file: file).isPinned("T2"))
        first.pinAll(); XCTAssertTrue(first.isPinned("T2"))
        // A ledger written before pinning existed has no "pinned" key.
        let old = #"[{"targetId":"T9","owner":{"botId":"x","scope":""},"title":"","url":"","openedAt":"2026-12-10T09:00:00Z"}]"#
        try old.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(BrowserBroker(file: file).isOwned("T9", by: BrowserOwner(botId: "x")))
        XCTAssertFalse(BrowserBroker(file: file).isPinned("T9"))
    }

    func testSignInLock() {
        let broker = BrowserBroker()
        XCTAssertFalse(broker.isLocked)
        broker.lockBrowser(); XCTAssertTrue(broker.isLocked); XCTAssertTrue(broker.lockMessage.contains("signing in"))
        broker.unlockBrowser(); XCTAssertFalse(broker.isLocked)
    }
}

final class CDPFilterTests: XCTestCase {
    let a = BrowserOwner(botId: "tester", scope: "g1")
    let b = BrowserOwner(botId: "frontend", scope: "g1")

    func info(_ id: String, type: String = "page", opener: String? = nil, title: String = "") -> [String: Any] {
        var i: [String: Any] = ["targetId": id, "type": type, "title": title, "url": "about:blank"]
        if let opener { i["openerId"] = opener }
        return i
    }
    func attached(_ id: String, session: String, parent: String? = nil, type: String = "page") -> [String: Any] {
        var m: [String: Any] = ["method": "Target.attachedToTarget", "params": ["sessionId": session, "targetInfo": info(id, type: type)]]
        if let parent { m["sessionId"] = parent }
        return m
    }

    /// A connection that has finished its start-up (Chrome had no tab of this bot, so a first tab T_A was created and attached).
    func connected(_ owner: BrowserOwner, _ broker: BrowserBroker, tab: String, session: String) -> CDPFilter {
        var f = CDPFilter(owner: owner, broker: broker)
        let list = f.start()
        let create = f.fromChrome(["id": list.toChrome[0]["id"] as! Int, "result": ["targetInfos": [[String: Any]]()]])
        _ = f.fromChrome(["id": create.toChrome[0]["id"] as! Int, "result": ["targetId": tab]])
        _ = f.fromChrome(attached(tab, session: session))
        return f
    }

    func testANewOwnerGetsABlankTabAndItsFirstMessagesWait() {
        let broker = BrowserBroker()
        var f = CDPFilter(owner: a, broker: broker)
        let start = f.start()
        XCTAssertEqual(start.toChrome.first?["method"] as? String, "Target.getTargets", "asks which tabs really exist first")
        XCTAssertTrue(f.fromClient(["id": 1, "method": "Browser.getVersion"]).toChrome.isEmpty, "held until the first tab exists")
        let listed = f.fromChrome(["id": start.toChrome[0]["id"] as! Int, "result": ["targetInfos": [info("T_USER")]]])
        XCTAssertEqual(listed.toChrome.first?["method"] as? String, "Target.createTarget", "none of its own: opens a blank one")
        let ready = f.fromChrome(["id": listed.toChrome[0]["id"] as! Int, "result": ["targetId": "T_A"]])
        XCTAssertEqual(ready.toChrome.first?["method"] as? String, "Browser.getVersion")
        XCTAssertTrue(ready.toClient.isEmpty, "Playwright never sees the internal replies")
        XCTAssertTrue(broker.isOwned("T_A", by: a))
    }

    func testAnOwnerWhoseSavedTabIsStillInChromeKeepsItAndGetsNoNewOne() {
        let broker = BrowserBroker(); broker.claim("T1", for: a)
        var f = CDPFilter(owner: a, broker: broker)
        let start = f.start()
        let r = f.fromChrome(["id": start.toChrome[0]["id"] as! Int, "result": ["targetInfos": [info("T1")]]])
        XCTAssertTrue(r.toChrome.isEmpty)
        XCTAssertTrue(broker.isOwned("T1", by: a))
        XCTAssertEqual(f.fromClient(["id": 1, "method": "Browser.getVersion"]).toChrome.count, 1)
    }

    /// The bug behind "initializeServer: Timeout 30000ms": the saved ledger listed a tab from before Chrome restarted.
    func testASavedTabThatChromeNoLongerHasIsDroppedAndTheBotStillGetsAFirstPage() {
        let broker = BrowserBroker(); broker.claim("T_OLD", for: a); broker.claim("T_B", for: b)
        var f = CDPFilter(owner: a, broker: broker)
        let start = f.start()
        let listed = f.fromChrome(["id": start.toChrome[0]["id"] as! Int, "result": ["targetInfos": [info("T_B")]]])
        XCTAssertNil(broker.owner(ofTab: "T_OLD"), "the dead tab is forgotten")
        XCTAssertTrue(broker.isOwned("T_B", by: b), "someone else's tab is left alone")
        XCTAssertEqual(listed.toChrome.first?["method"] as? String, "Target.createTarget")
        _ = f.fromChrome(["id": listed.toChrome[0]["id"] as! Int, "result": ["targetId": "T_NEW"]])
        XCTAssertEqual(broker.tabs(of: a).map(\.targetId), ["T_NEW"])
    }

    func testAFailedListingDropsNothing() {
        let broker = BrowserBroker(); broker.claim("T1", for: a)
        var f = CDPFilter(owner: a, broker: broker)
        let start = f.start()
        _ = f.fromChrome(["id": start.toChrome[0]["id"] as! Int, "error": ["code": -1, "message": "busy"]])
        XCTAssertTrue(broker.isOwned("T1", by: a))
    }

    /// Tester's case: a new page is announced while the bot's own createTarget is waiting, right after start-up.
    func testAPageAnnouncedAtStartUpAndAClientCreateRightAfterBothArrive() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        _ = f.fromClient(["id": 5, "method": "Target.createTarget", "params": ["url": "about:blank"]])
        XCTAssertTrue(f.fromChrome(attached("T_N2", session: "S2")).toClient.isEmpty)
        let r = f.fromChrome(["id": 5, "result": ["targetId": "T_N2"]])
        XCTAssertEqual(r.toClient.count, 2); XCTAssertTrue(broker.isOwned("T_N2", by: a))
    }

    func testOtherBotsTabsAreHiddenAndDetached() {
        let broker = BrowserBroker(); broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        let o = f.fromChrome(attached("T_B", session: "SB"))
        XCTAssertTrue(o.toClient.isEmpty)
        XCTAssertEqual(o.toChrome.first?["method"] as? String, "Target.detachFromTarget")
        let detachId = o.toChrome[0]["id"] as! Int
        XCTAssertTrue(f.fromChrome(["id": detachId, "result": [String: Any]()]).toClient.isEmpty, "the reply to our own detach is swallowed")
        XCTAssertTrue(f.fromChrome(["method": "Target.targetCreated", "params": ["targetInfo": info("T_B")]]).toClient.isEmpty)
        XCTAssertTrue(f.fromChrome(["method": "Page.loadEventFired", "sessionId": "SB", "params": [String: Any]()]).toClient.isEmpty)
    }

    func testGetTargetsListsOnlyOwnTabs() {
        let broker = BrowserBroker(); broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        _ = f.fromClient(["id": 5, "method": "Target.getTargets"])
        let r = f.fromChrome(["id": 5, "result": ["targetInfos": [info("T_A"), info("T_B"), info("T_X")]]])
        let ids = ((r.toClient[0]["result"] as! [String: Any])["targetInfos"] as! [[String: Any]]).map { $0["targetId"] as! String }
        XCTAssertEqual(ids, ["T_A"])
    }

    func testReachingForAnotherBotsTabIsRefused() {
        let broker = BrowserBroker(); broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        for method in ["Target.attachToTarget", "Target.closeTarget", "Target.activateTarget", "Target.getTargetInfo"] {
            let o = f.fromClient(["id": 7, "method": method, "params": ["targetId": "T_B"]])
            XCTAssertTrue(o.toChrome.isEmpty, method)
            XCTAssertTrue((((o.toClient.first?["error"]) as? [String: Any])?["message"] as? String ?? "").hasPrefix(CDPFilter.foreignTabMessage), method)
        }
        XCTAssertTrue(broker.isOwned("T_B", by: b), "and it's still theirs")
        // A session id it was never given is refused too, even if it guesses one.
        let guess = f.fromClient(["id": 8, "method": "Runtime.evaluate", "sessionId": "SB", "params": ["expression": "1"]])
        XCTAssertTrue(guess.toChrome.isEmpty); XCTAssertNotNil(guess.toClient.first?["error"])
        XCTAssertTrue(f.fromClient(["id": 9, "method": "Target.detachFromTarget", "params": ["sessionId": "SB"]]).toChrome.isEmpty)
    }

    func testOwnTabsWorkNormally() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        let o = f.fromClient(["id": 3, "method": "Page.navigate", "sessionId": "SA", "params": ["url": "https://x"]])
        XCTAssertEqual(o.toChrome.count, 1)
        XCTAssertEqual(f.fromChrome(["id": 3, "sessionId": "SA", "result": [String: Any]()]).toClient.count, 1)
        // Opening and closing its own tab.
        _ = f.fromClient(["id": 4, "method": "Target.createTarget", "params": ["url": "about:blank"]])
        _ = f.fromChrome(["id": 4, "result": ["targetId": "T_A2"]])
        XCTAssertTrue(broker.isOwned("T_A2", by: a))
        XCTAssertEqual(f.fromClient(["id": 5, "method": "Target.closeTarget", "params": ["targetId": "T_A2"]]).toChrome.count, 1)
        _ = f.fromChrome(["id": 5, "result": ["success": true]])
        XCTAssertNil(broker.owner(ofTab: "T_A2"))
    }

    func testFramesAndWorkersOfAnOwnedTabStayAttached() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        XCTAssertEqual(f.fromChrome(attached("F1", session: "SF", parent: "SA", type: "iframe")).toClient.count, 1)
        XCTAssertEqual(f.fromChrome(["method": "Runtime.executionContextCreated", "sessionId": "SF", "params": [String: Any]()]).toClient.count, 1)
    }

    func testAPopupOfAnOwnedTabBelongsToTheSameBot() {
        let broker = BrowserBroker()
        var fa = connected(a, broker, tab: "T_A", session: "SA")
        var fb = connected(b, broker, tab: "T_B", session: "SB")
        let popup: [String: Any] = ["method": "Target.attachedToTarget", "params": ["sessionId": "SP", "targetInfo": info("T_P", opener: "T_A")]]
        XCTAssertTrue(fb.fromChrome(popup).toClient.isEmpty, "the other bot doesn't get it")
        XCTAssertEqual(fa.fromChrome(popup).toClient.count, 1)
        XCTAssertTrue(broker.isOwned("T_P", by: a))
    }

    func testBotsCantCloseChrome() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        for method in ["Browser.close", "Target.disposeBrowserContext", "Browser.crash"] {
            let o = f.fromClient(["id": 2, "method": method])
            XCTAssertTrue(o.toChrome.isEmpty, method); XCTAssertNotNil(o.toClient.first?["error"])
        }
    }

    func testSignInLockRefusesEverythingWithAPlainMessage() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        broker.lockBrowser()
        let o = f.fromClient(["id": 2, "method": "Page.navigate", "sessionId": "SA", "params": ["url": "https://x"]])
        XCTAssertTrue(o.toChrome.isEmpty)
        XCTAssertTrue((((o.toClient[0]["error"]) as? [String: Any])?["message"] as? String ?? "").contains("signing in"))
        broker.unlockBrowser()
        XCTAssertEqual(f.fromClient(["id": 3, "method": "Page.navigate", "sessionId": "SA", "params": ["url": "https://x"]]).toChrome.count, 1)
    }

    func testDownloadsOnlyReachTheBotThatStartedThem() {
        let broker = BrowserBroker()
        var fa = connected(a, broker, tab: "T_A", session: "SA")
        var fb = connected(b, broker, tab: "T_B", session: "SB")
        let begin: [String: Any] = ["method": "Browser.downloadWillBegin", "params": ["frameId": "T_A", "guid": "g1", "url": "u"]]
        XCTAssertEqual(fa.fromChrome(begin).toClient.count, 1); XCTAssertTrue(fb.fromChrome(begin).toClient.isEmpty)
        let progress: [String: Any] = ["method": "Browser.downloadProgress", "params": ["guid": "g1", "state": "completed"]]
        XCTAssertTrue(fb.fromChrome(progress).toClient.isEmpty); XCTAssertEqual(fa.fromChrome(progress).toClient.count, 1)
    }

    func testClosedTabsAreForgottenAndTitlesTracked() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        _ = f.fromChrome(["method": "Target.targetInfoChanged", "params": ["targetInfo": info("T_A", title: "Inbox")]])
        XCTAssertEqual(broker.tabs(of: a).first?.title, "Inbox")
        _ = f.fromChrome(["method": "Target.targetDestroyed", "params": ["targetId": "T_A"]])
        XCTAssertTrue(broker.tabs(of: a).isEmpty)
    }

    func testSessionOnlyCommandsMustNameTheBotsOwnSession() {
        let broker = BrowserBroker(); broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        let foreign = f.fromClient(["id": 2, "method": "Target.sendMessageToTarget", "params": ["sessionId": "SB", "message": "{}"]])
        XCTAssertTrue(foreign.toChrome.isEmpty); XCTAssertNotNil(foreign.toClient.first?["error"])
        let own = f.fromClient(["id": 3, "method": "Target.sendMessageToTarget", "params": ["sessionId": "SA", "message": "{}"]])
        XCTAssertEqual(own.toChrome.count, 1)
    }

    func testBrowserWideCommandsAreRefused() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        for method in ["Browser.grantPermissions", "Browser.resetPermissions", "Target.createBrowserContext", "SystemInfo.getProcessInfo",
                       "Network.getAllCookies", "Storage.getCookies",
                       // sign-in wipes and renderer crashes
                       "Network.clearBrowserCookies", "Network.deleteCookies", "Network.setCookie", "Network.setCookies",
                       "Network.clearBrowserCache", "Storage.clearDataForOrigin", "Page.crash"] {
            let o = f.fromClient(["id": 2, "method": method])
            XCTAssertTrue(o.toChrome.isEmpty, method); XCTAssertNotNil(o.toClient.first?["error"], method)
        }
        // A page's own work is untouched.
        XCTAssertEqual(f.fromClient(["id": 3, "method": "Network.getCookies", "sessionId": "SA", "params": ["urls": ["https://x"]]]).toChrome.count, 1)
    }

    // MARK: A tab opened before its createTarget reply (Tester's Bug 1)

    func testANewTabAnnouncedBeforeTheReplyIsHeldThenGivenToTheBotThatOpenedIt() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        XCTAssertEqual(f.fromClient(["id": 10, "method": "Target.createTarget", "params": ["url": "about:blank"]]).toChrome.count, 1)
        // Chrome announces the new tab first.
        let early = f.fromChrome(attached("T_NEW", session: "SN"))
        XCTAssertTrue(early.toClient.isEmpty && early.toChrome.isEmpty, "held, not dropped or detached")
        let reply = f.fromChrome(["id": 10, "result": ["targetId": "T_NEW"]])
        XCTAssertEqual(reply.toClient.count, 2, "the announcement, then the reply, in Chrome's order")
        XCTAssertEqual(reply.toClient[0]["method"] as? String, "Target.attachedToTarget")
        XCTAssertEqual(reply.toClient[1]["id"] as? Int, 10)
        XCTAssertTrue(reply.toChrome.isEmpty); XCTAssertTrue(broker.isOwned("T_NEW", by: a))
        // The new tab works.
        XCTAssertEqual(f.fromClient(["id": 11, "method": "Page.enable", "sessionId": "SN"]).toChrome.count, 1)
    }

    func testTwoBotsOpeningTabsAtOnceEachGetOnlyTheirOwn() {
        let broker = BrowserBroker()
        var fa = connected(a, broker, tab: "T_A", session: "SA")
        var fb = connected(b, broker, tab: "T_B", session: "SB")
        _ = fa.fromClient(["id": 10, "method": "Target.createTarget", "params": ["url": "about:blank"]])
        _ = fb.fromClient(["id": 20, "method": "Target.createTarget", "params": ["url": "about:blank"]])
        // Both new tabs are announced to both connections, before either reply.
        for f in [0, 1] {
            for (t, s) in [("T_NEWA", "S1"), ("T_NEWB", "S2")] {
                let o = f == 0 ? fa.fromChrome(attached(t, session: s)) : fb.fromChrome(attached(t, session: s))
                XCTAssertTrue(o.toClient.isEmpty && o.toChrome.isEmpty)
            }
        }
        let ra = fa.fromChrome(["id": 10, "result": ["targetId": "T_NEWA"]])
        XCTAssertEqual(ra.toClient.compactMap { $0["method"] as? String }, ["Target.attachedToTarget"], "A keeps its own announcement only")
        let attachedToA = (ra.toClient[0]["params"] as! [String: Any])["targetInfo"] as! [String: Any]
        XCTAssertEqual(attachedToA["targetId"] as? String, "T_NEWA")
        XCTAssertEqual(ra.toChrome.first?["method"] as? String, "Target.detachFromTarget", "and detaches the other bot's")
        let rb = fb.fromChrome(["id": 20, "result": ["targetId": "T_NEWB"]])
        let attachedToB = (rb.toClient[0]["params"] as! [String: Any])["targetInfo"] as! [String: Any]
        XCTAssertEqual(attachedToB["targetId"] as? String, "T_NEWB")
        XCTAssertTrue(broker.isOwned("T_NEWA", by: a)); XCTAssertTrue(broker.isOwned("T_NEWB", by: b))
    }

    func testANewTabNobodyAskedForIsStillDetachedAtOnce() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        let o = f.fromChrome(attached("T_USER", session: "SU"))   // a tab you opened by hand, no createTarget in flight
        XCTAssertTrue(o.toClient.isEmpty); XCTAssertEqual(o.toChrome.first?["method"] as? String, "Target.detachFromTarget")
    }

    func testAFailedCreateReleasesWhatWasHeld() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        _ = f.fromClient(["id": 10, "method": "Target.createTarget", "params": ["url": "about:blank"]])
        _ = f.fromChrome(attached("T_X", session: "SX"))
        let r = f.fromChrome(["id": 10, "error": ["code": -32000, "message": "no"]])
        XCTAssertEqual(r.toClient.count, 1, "just the error")
        XCTAssertEqual(r.toChrome.first?["method"] as? String, "Target.detachFromTarget")
    }

    // MARK: newCDPSession (a session on the browser itself)

    func testNewCDPSessionOnOwnTabWorksThroughABrowserSession() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        // Playwright: Target.attachToBrowserTarget, then Target.attachToTarget on that session.
        XCTAssertEqual(f.fromClient(["id": 20, "method": "Target.attachToBrowserTarget"]).toChrome.count, 1)
        // Chrome announces the browser session BEFORE it answers (seen in the real trace): it must not be detached as "not yours".
        let announce = f.fromChrome(["method": "Target.attachedToTarget", "params": ["sessionId": "BS", "targetInfo": info("BROWSER", type: "browser")]])
        XCTAssertEqual(announce.toClient.count, 1); XCTAssertTrue(announce.toChrome.isEmpty, "no detach")
        XCTAssertEqual(f.fromChrome(["id": 20, "result": ["sessionId": "BS"]]).toClient.count, 1)
        let attach = f.fromClient(["id": 21, "method": "Target.attachToTarget", "sessionId": "BS", "params": ["targetId": "T_A", "flatten": true]])
        XCTAssertEqual(attach.toChrome.count, 1, "its own tab, on the browser session")
        let r = f.fromChrome(["id": 21, "sessionId": "BS", "result": ["sessionId": "SA2"]])
        XCTAssertEqual(r.toClient.count, 1, "the answer reaches the bot with its session id")
        // The new session is the bot's own and works; a nonsense one still doesn't.
        XCTAssertEqual(f.fromClient(["id": 22, "method": "Runtime.evaluate", "sessionId": "SA2", "params": ["expression": "1"]]).toChrome.count, 1)
        XCTAssertNotNil(f.fromClient(["id": 23, "method": "Runtime.evaluate", "sessionId": "SX"]).toClient.first?["error"])
    }

    func testABrowserSessionGetsTheSameRulesAsTheMainConnection() {
        let broker = BrowserBroker(); broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        _ = f.fromClient(["id": 20, "method": "Target.attachToBrowserTarget"]); _ = f.fromChrome(["id": 20, "result": ["sessionId": "BS"]])
        // An unrequested browser-type announcement is not accepted.
        let stray = f.fromChrome(["method": "Target.attachedToTarget", "params": ["sessionId": "BX", "targetInfo": info("BROWSER", type: "browser")]])
        XCTAssertTrue(stray.toClient.isEmpty); XCTAssertEqual(stray.toChrome.first?["method"] as? String, "Target.detachFromTarget")
        let foreign = f.fromClient(["id": 21, "method": "Target.attachToTarget", "sessionId": "BS", "params": ["targetId": "T_B"]])
        XCTAssertTrue(foreign.toChrome.isEmpty)
        let msg = ((foreign.toClient.first?["error"]) as? [String: Any])?["message"] as? String ?? ""
        XCTAssertTrue(msg.hasPrefix(CDPFilter.foreignTabMessage) && msg.contains("Target.attachToTarget") && msg.contains("T_B"), msg)
        XCTAssertEqual(foreign.toClient.first?["sessionId"] as? String, "BS", "the refusal comes back on the session it was sent on")
        for method in ["Browser.close", "Target.createBrowserContext", "Network.getAllCookies"] {
            XCTAssertTrue(f.fromClient(["id": 22, "method": method, "sessionId": "BS"]).toChrome.isEmpty, method)
        }
        // Targets listed through it are filtered too.
        _ = f.fromClient(["id": 24, "method": "Target.getTargets", "sessionId": "BS"])
        let list = f.fromChrome(["id": 24, "sessionId": "BS", "result": ["targetInfos": [info("T_A"), info("T_B")]]])
        let ids = ((list.toClient[0]["result"] as! [String: Any])["targetInfos"] as! [[String: Any]]).map { $0["targetId"] as! String }
        XCTAssertEqual(ids, ["T_A"])
        // And another bot's tab announced on it is detached, not shown.
        let o = f.fromChrome(["method": "Target.attachedToTarget", "sessionId": "BS", "params": ["sessionId": "SB", "targetInfo": info("T_B")]])
        XCTAssertTrue(o.toClient.isEmpty); XCTAssertEqual(o.toChrome.first?["method"] as? String, "Target.detachFromTarget")
    }

    func testABotCantCloseATabKeptOpenForTheUser() {
        let broker = BrowserBroker()
        var f = connected(a, broker, tab: "T_A", session: "SA")
        broker.setPinned("T_A", true)
        let byId = f.fromClient(["id": 30, "method": "Target.closeTarget", "params": ["targetId": "T_A"]])
        XCTAssertTrue(byId.toChrome.isEmpty); XCTAssertEqual(((byId.toClient.first?["error"]) as? [String: Any])?["message"] as? String, CDPFilter.pinnedMessage)
        let viaPage = f.fromClient(["id": 31, "method": "Page.close", "sessionId": "SA"])
        XCTAssertTrue(viaPage.toChrome.isEmpty); XCTAssertNotNil(viaPage.toClient.first?["error"])
        XCTAssertEqual(f.fromClient(["id": 32, "method": "Page.navigate", "sessionId": "SA", "params": ["url": "https://x"]]).toChrome.count, 1, "it can still use it")
        broker.setPinned("T_A", false)
        XCTAssertEqual(f.fromClient(["id": 33, "method": "Target.closeTarget", "params": ["targetId": "T_A"]]).toChrome.count, 1)
    }

    // MARK: Shared tabs (every bot can use every tab)

    func testWithSharedTabsABotSeesAndUsesEveryTab() {
        let broker = BrowserBroker(); broker.sharedTabs = true
        broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        // The other bot's tab, and one you opened by hand, are announced and attachable.
        XCTAssertEqual(f.fromChrome(attached("T_B", session: "SB")).toClient.count, 1)
        let o = f.fromChrome(attached("T_USER", session: "SU"))
        XCTAssertEqual(o.toClient.count, 1); XCTAssertTrue(o.toChrome.isEmpty, "not detached")
        _ = f.fromClient(["id": 5, "method": "Target.getTargets"])
        let r = f.fromChrome(["id": 5, "result": ["targetInfos": [info("T_A"), info("T_B"), info("T_USER")]]])
        XCTAssertEqual(((r.toClient[0]["result"] as! [String: Any])["targetInfos"] as! [[String: Any]]).count, 3)
        for method in ["Target.attachToTarget", "Target.activateTarget", "Target.getTargetInfo"] {
            XCTAssertEqual(f.fromClient(["id": 6, "method": method, "params": ["targetId": "T_B"]]).toChrome.count, 1, method)
        }
        // Driving the other bot's tab through its session works too.
        XCTAssertEqual(f.fromClient(["id": 7, "method": "Runtime.evaluate", "sessionId": "SB", "params": ["expression": "document.title"]]).toChrome.count, 1)
        XCTAssertEqual(f.fromChrome(["method": "Page.loadEventFired", "sessionId": "SB", "params": [String: Any]()]).toClient.count, 1)
        XCTAssertEqual(f.fromChrome(["method": "Target.targetCreated", "params": ["targetInfo": info("T_B")]]).toClient.count, 1)
        // And it can close it, unless it's pinned.
        XCTAssertEqual(f.fromClient(["id": 8, "method": "Target.closeTarget", "params": ["targetId": "T_B"]]).toChrome.count, 1)
        broker.setPinned("T_B", true)
        XCTAssertTrue(f.fromClient(["id": 9, "method": "Target.closeTarget", "params": ["targetId": "T_B"]]).toChrome.isEmpty)
    }

    func testSharedTabsStillRefuseTheKillCommandsAndRespectTheLock() {
        let broker = BrowserBroker(); broker.sharedTabs = true
        var f = connected(a, broker, tab: "T_A", session: "SA")
        for method in ["Browser.close", "Target.disposeBrowserContext", "Network.clearBrowserCookies", "Network.getAllCookies", "Page.crash",
                       "Storage.clearDataForOrigin", "Target.createBrowserContext"] {
            XCTAssertTrue(f.fromClient(["id": 2, "method": method]).toChrome.isEmpty, method)
        }
        broker.lockBrowser()
        XCTAssertTrue(f.fromClient(["id": 3, "method": "Target.getTargets"]).toChrome.isEmpty)
        broker.unlockBrowser()
        XCTAssertEqual(f.fromClient(["id": 4, "method": "Target.getTargets"]).toChrome.count, 1)
    }

    func testSharedTabsUsePagesThatAreAlreadyOpenInsteadOfOpeningABlankOne() {
        let broker = BrowserBroker(); broker.sharedTabs = true
        var f = CDPFilter(owner: a, broker: broker)
        let start = f.start()
        let listed = f.fromChrome(["id": start.toChrome[0]["id"] as! Int, "result": ["targetInfos": [info("T_USER")]]])
        XCTAssertTrue(listed.toChrome.isEmpty, "Playwright gets its first page from the open ones")
        // With nothing open, it still gets a blank one.
        var g = CDPFilter(owner: b, broker: broker)
        let s2 = g.start()
        XCTAssertEqual(g.fromChrome(["id": s2.toChrome[0]["id"] as! Int, "result": ["targetInfos": [[String: Any]]()]]).toChrome.first?["method"] as? String, "Target.createTarget")
    }

    func testTurningSharedTabsOffTakesBackOtherBotsTabsAtOnce() {
        let broker = BrowserBroker(); broker.sharedTabs = true
        broker.claim("T_B", for: b)
        var f = connected(a, broker, tab: "T_A", session: "SA")
        _ = f.fromChrome(attached("T_B", session: "SB"))
        XCTAssertEqual(f.fromClient(["id": 1, "method": "Runtime.evaluate", "sessionId": "SB"]).toChrome.count, 1)
        broker.sharedTabs = false
        let refused = f.fromClient(["id": 2, "method": "Runtime.evaluate", "sessionId": "SB"])
        XCTAssertTrue(refused.toChrome.isEmpty); XCTAssertNotNil(refused.toClient.first?["error"])
        XCTAssertTrue(f.fromChrome(["method": "Page.loadEventFired", "sessionId": "SB", "params": [String: Any]()]).toClient.isEmpty, "and its events stop")
        XCTAssertTrue(f.fromClient(["id": 3, "method": "Target.attachToTarget", "params": ["targetId": "T_B"]]).toChrome.isEmpty)
        XCTAssertEqual(f.fromClient(["id": 4, "method": "Runtime.evaluate", "sessionId": "SA"]).toChrome.count, 1, "its own tab is untouched")
    }

    func testSharedTabsIsOffByDefaultInTheBrokerSoIsolationHoldsUnlessTheAppTurnsItOn() {
        XCTAssertFalse(BrowserBroker().sharedTabs)
    }
}
