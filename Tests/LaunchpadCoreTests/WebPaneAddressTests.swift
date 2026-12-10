import XCTest
@testable import LaunchpadCore

final class WebPaneAddressTests: XCTestCase {
    let port = SharedBrowser.defaultPort

    func refused(_ raw: String, resolve: @escaping @Sendable (String) -> [String] = WebPaneService.resolveAddresses) async -> Bool {
        await WebPaneService.checkURLResolved(raw, resolve: resolve).url == nil
    }

    func testEverySpellingOfThisMachineOnTheDebugPortIsRefused() async {
        for host in ["127.0.0.1", "127.1", "127.0.1", "0x7f000001", "0177.0.0.1", "2130706433", "127.255.255.254", "0.0.0.0", "0",
                     "[::1]", "[::]", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]", "[::ffff:7f00:1]", "localhost", "LOCALHOST"] {
            let refusedIt = await refused("http://\(host):\(port)/json")
            XCTAssertTrue(refusedIt, "\(host) should be refused on the debug port")
        }
    }

    func testANameThatPointsAtThisMachineIsRefused() async {
        // What a service like nip.io does: a name that resolves to loopback. The resolver is faked so the test needs no network.
        let isRefused = await refused("http://127.0.0.1.nip.io:\(port)/", resolve: { host in host.hasSuffix("nip.io") ? ["127.0.0.1"] : [] })
        XCTAssertTrue(isRefused)
        let v6 = await refused("http://rebind.example:\(port)/", resolve: { _ in ["::1"] })
        XCTAssertTrue(v6)
        let mixed = await refused("http://rebind.example:\(port)/", resolve: { _ in ["93.184.216.34", "127.0.0.1"] })
        XCTAssertTrue(mixed, "any address that is this machine is enough")
    }

    func testOtherPortsAndOtherMachinesAreFine() async {
        for raw in ["http://127.0.0.1:3000/", "http://localhost:5173/app", "http://127.1:8080/", "https://example.com/", "http://[::1]:3000/"] {
            let blocked = await refused(raw)
            XCTAssertFalse(blocked, raw)
        }
        let elsewhere = await refused("http://example.org:\(port)/", resolve: { _ in ["93.184.216.34"] })
        XCTAssertFalse(elsewhere, "the port alone isn't the problem; where it goes is")
        let unresolved = await refused("http://nope.invalid:\(port)/", resolve: { _ in [] })
        XCTAssertFalse(unresolved, "a name that doesn't resolve can't load, so it isn't refused here")
    }

    func testTheOldChecksStillApply() async {
        for raw in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "ftp://example.com/", ""] {
            let blocked = await refused(raw)
            XCTAssertTrue(blocked, raw)
        }
    }

    func testBrowserIPv4ReadsNumbersTheWayABrowserDoes() {
        XCTAssertEqual(WebPaneService.browserIPv4("0177.0.0.1"), "127.0.0.1")
        XCTAssertEqual(WebPaneService.browserIPv4("127.1"), "127.0.0.1")
        XCTAssertEqual(WebPaneService.browserIPv4("0x7f.1"), "127.0.0.1")
        XCTAssertEqual(WebPaneService.browserIPv4("0x7f000001"), "127.0.0.1")
        XCTAssertEqual(WebPaneService.browserIPv4("2130706433"), "127.0.0.1")
        XCTAssertEqual(WebPaneService.browserIPv4("017700000001"), "127.0.0.1")
        XCTAssertEqual(WebPaneService.browserIPv4("127.0.0.1."), "127.0.0.1", "a trailing dot is allowed")
        XCTAssertEqual(WebPaneService.browserIPv4("0"), "0.0.0.0")
        XCTAssertEqual(WebPaneService.browserIPv4("0x"), "0.0.0.0", "the URL standard reads a bare 0x as 0")
        XCTAssertEqual(WebPaneService.browserIPv4("10.0.0.1"), "10.0.0.1")
        for notAnAddress in ["example.com", "1.2.3.4.5", "256.1.1.1", "1.2.3.256", "08.1", "", "a.b"] {
            XCTAssertNil(WebPaneService.browserIPv4(notAnAddress), notAnAddress)
        }
    }

    func testIsThisMachine() {
        for a in ["127.0.0.1", "127.9.9.9", "0.0.0.0", "::1", "::", "::ffff:127.0.0.1", "::ffff:0.0.0.0"] { XCTAssertTrue(WebPaneService.isThisMachine(a), a) }
        for a in ["8.8.8.8", "192.168.1.5", "10.0.0.1", "2606:4700::1111", "::ffff:8.8.8.8", "126.255.255.255", "not an address"] { XCTAssertFalse(WebPaneService.isThisMachine(a), a) }
    }

    func testResolveAddressesReadsOddSpellings() {
        XCTAssertTrue(WebPaneService.resolveAddresses("127.1").contains("127.0.0.1"))
        XCTAssertTrue(WebPaneService.resolveAddresses("0x7f000001").contains("127.0.0.1"))
        XCTAssertTrue(WebPaneService.resolveAddresses("2130706433").contains("127.0.0.1"))
        XCTAssertTrue(WebPaneService.resolveAddresses("::1").contains("::1"))
    }

    func testOpenAndGotoUseTheResolvedCheck() async {
        let broker = BrowserBroker(), pane = FakePane()
        let owner = BrowserOwner(botId: "tester", scope: "g"), token = broker.issueToken(for: owner)
        let s = WebPaneService(broker: broker, host: pane) { broker.owner(forToken: $0) }
        let r = await s.handle(WebPaneRequest(token: token, action: "open", url: "http://127.1:\(port)/json"))
        XCTAssertFalse(r.ok)
        XCTAssertTrue(pane.tabs.isEmpty, "nothing was opened")
        let okOpen = await s.handle(WebPaneRequest(token: token, action: "open", url: "https://example.com"))
        XCTAssertTrue(okOpen.ok)
        let tab = "wk-1"
        let g = await s.handle(WebPaneRequest(token: token, action: "goto", tab: tab, url: "http://0x7f000001:\(port)/"))
        XCTAssertFalse(g.ok)
        XCTAssertFalse(pane.log.contains("goto \(tab)"), "a refused address never reaches the browser")
    }
}
