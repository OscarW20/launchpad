import XCTest
@testable import LaunchpadCore

/// Replaces `BrowserHoldTests.swift` and the `SharedBrowserTests` class at the end of `EngineCommandTests.swift`.
final class SharedBrowserAttachTests: XCTestCase {
    let browser = Connector(id: "playwright", name: "Browser", kind: .stdio, command: "npx", args: ["-y", "@playwright/mcp@latest", "--isolated"])

    func testAttachDropsFlagsThatStartABrowserOfItsOwnAndAddsTheEndpoint() {
        let c = Connector(id: "playwright", name: "Browser", kind: .stdio, command: "npx",
                          args: ["-y", "@playwright/mcp@latest", "--isolated", "--headless", "--no-sandbox", "--port", "1", "--user-data-dir", "/x", "--cdp-endpoint=old", "--caps=vision"])
        XCTAssertEqual(SharedBrowser.attachArguments(from: c, endpoint: "http://127.0.0.1:9333"),
                       ["-y", "@playwright/mcp@latest", "--caps=vision", "--cdp-endpoint", "http://127.0.0.1:9333"])
    }

    func testRunsAttachToTheAppsBrowser() throws {
        var o = RunOptions()
        o.manageConnectors = true
        o.connectors = [browser, Connector(id: "notion", name: "Notion", kind: .http, url: "https://mcp.notion.com/mcp")]
        o.sandboxProfile = "(version 1)(allow default)"
        o.sharedBrowserURL = SharedBrowser.endpoint(port: 9333)
        let a = EngineCommand.invocation(for: Bot(id: "t", name: "T"), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil, options: o).arguments
        let json = a[a.firstIndex(of: "--mcp-config")! + 1]
        let servers = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["mcpServers"] as? [String: Any])
        let pw = try XCTUnwrap(servers["playwright"] as? [String: Any])
        let args = try XCTUnwrap(pw["args"] as? [String])
        XCTAssertEqual(Array(args.suffix(2)), ["--cdp-endpoint", "http://127.0.0.1:9333"])
        XCTAssertFalse(args.contains("--isolated"))
        XCTAssertNotNil(servers["notion"], "other apps are untouched")
        XCTAssertTrue(a[a.firstIndex(of: "--allowedTools")! + 1].contains("mcp__playwright"), "same server name, so permissions don't change")
    }

    func testWithoutTheAppsBrowserItStillWorksPerRun() {
        XCTAssertEqual(MCPConfig.adjusted([browser], sandboxed: true).first?.args.last, "--no-sandbox")
    }

    func testChromeIsStartedVisibleOnALocalPortWithASavedProfile() {
        let a = SharedBrowser.chromeArguments(port: 9333, profileDir: "/p")
        XCTAssertTrue(a.contains("--remote-debugging-port=9333"))
        XCTAssertTrue(a.contains("--remote-debugging-address=127.0.0.1"))
        XCTAssertTrue(a.contains("--user-data-dir=/p"))
        XCTAssertFalse(a.contains("--headless"))
    }

    func testOnlyChromesDebuggerAnswerCounts() {
        XCTAssertTrue(SharedBrowser.isDebuggerAnswer(#"{"Browser":"Chrome/1","webSocketDebuggerUrl":"ws://127.0.0.1:9333/devtools/browser/x"}"#))
        XCTAssertFalse(SharedBrowser.isDebuggerAnswer("<html>nope</html>"))
        XCTAssertFalse(SharedBrowser.isDebuggerAnswer(#"{"Browser":"x"}"#))
    }

    func testWaitHelpers() {
        XCTAssertEqual(SharedBrowser.runWaitSeconds, 20)
        XCTAssertEqual(SharedBrowser.polls(seconds: 20), 40)
        XCTAssertEqual(SharedBrowser.polls(seconds: 0), 1)
        XCTAssertTrue(SharedBrowser.fallbackNote(bot: "Tester", waitedSeconds: 20).contains("Tester"))
    }
}
