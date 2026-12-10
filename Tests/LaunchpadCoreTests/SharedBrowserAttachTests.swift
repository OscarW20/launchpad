import XCTest
@testable import LaunchpadCore

/// Replaces `BrowserHoldTests.swift` and the `SharedBrowserTests` class at the end of `EngineCommandTests.swift`.
final class SharedBrowserAttachTests: XCTestCase {
    let browser = Connector(id: "playwright", name: "Browser", kind: .stdio, command: "npx", args: ["-y", "@playwright/mcp@latest", "--isolated"])

    func testAttachDropsFlagsThatStartABrowserOfItsOwnAndAddsTheEndpoint() {
        let c = Connector(id: "playwright", name: "Browser", kind: .stdio, command: "npx",
                          args: ["-y", "@playwright/mcp@latest", "--isolated", "--headless", "--no-sandbox", "--port", "1", "--user-data-dir", "/x", "--cdp-endpoint=old", "--caps=vision"])
        XCTAssertEqual(SharedBrowser.attachArguments(from: c, endpoint: "http://127.0.0.1:6666"),
                       ["-y", "@playwright/mcp@latest", "--caps=vision", "--cdp-endpoint", "http://127.0.0.1:6666"])
    }

    func testRunsAttachToTheAppsBrowser() throws {
        var o = RunOptions()
        o.manageConnectors = true
        o.connectors = [browser, Connector(id: "notion", name: "Notion", kind: .http, url: "https://mcp.notion.com/mcp")]
        o.sandboxProfile = "(version 1)(allow default)"
        o.sharedBrowserURL = SharedBrowser.endpoint(port: 6666)
        let a = EngineCommand.invocation(for: Bot(id: "t", name: "T"), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil, options: o).arguments
        let json = a[a.firstIndex(of: "--mcp-config")! + 1]
        let servers = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["mcpServers"] as? [String: Any])
        let pw = try XCTUnwrap(servers["playwright"] as? [String: Any])
        let args = try XCTUnwrap(pw["args"] as? [String])
        XCTAssertEqual(Array(args.suffix(2)), ["--cdp-endpoint", "http://127.0.0.1:6666"])
        XCTAssertFalse(args.contains("--isolated"))
        XCTAssertNotNil(servers["notion"], "other apps are untouched")
        XCTAssertTrue(a[a.firstIndex(of: "--allowedTools")! + 1].contains("mcp__playwright"), "same server name, so permissions don't change")
    }

    func testWithoutTheAppsBrowserItStillWorksPerRun() {
        XCTAssertEqual(MCPConfig.adjusted([browser], sandboxed: true).first?.args.last, "--no-sandbox")
    }

    func testChromeIsStartedVisibleOnALocalPortWithASavedProfile() {
        let a = SharedBrowser.chromeArguments(port: 6666, profileDir: "/p")
        XCTAssertTrue(a.contains("--remote-debugging-port=6666"))
        XCTAssertTrue(a.contains("--remote-debugging-address=127.0.0.1"))
        XCTAssertTrue(a.contains("--user-data-dir=/p"))
        XCTAssertFalse(a.contains("--headless"))
    }

    func testOnlyChromesDebuggerAnswerCounts() {
        XCTAssertTrue(SharedBrowser.isDebuggerAnswer(#"{"Browser":"Chrome/1","webSocketDebuggerUrl":"ws://127.0.0.1:6666/devtools/browser/x"}"#))
        XCTAssertFalse(SharedBrowser.isDebuggerAnswer("<html>nope</html>"))
        XCTAssertFalse(SharedBrowser.isDebuggerAnswer(#"{"Browser":"x"}"#))
    }

    func testWaitHelpers() {
        XCTAssertEqual(SharedBrowser.runWaitSeconds, 20)
        XCTAssertEqual(SharedBrowser.polls(seconds: 20), 40)
        XCTAssertEqual(SharedBrowser.polls(seconds: 0), 1)
        XCTAssertTrue(SharedBrowser.fallbackNote(bot: "Tester", waitedSeconds: 20).contains("Tester"))
    }

    func testTheRunsBrowserTokenReachesTheInvocationSoTheAppCanBindItToTheProcess() {
        var o = RunOptions(); o.browserToken = "tok"
        for engine in [BotEngine.claude, .codex] {
            let inv = EngineCommand.invocation(for: Bot(id: "b", name: "B", engine: engine), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil, options: o)
            XCTAssertEqual(inv.browserToken, "tok", "\(engine)")
        }
        XCTAssertNil(EngineCommand.invocation(for: Bot(id: "b", name: "B"), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil).browserToken)
    }

    func testChromesDebugPortIsOneChromeWontLoadPagesFromAndBotsCantConnectTo() {
        // Chrome's restricted (unsafe) ports include 6665-6669.
        XCTAssertTrue((6665...6669).contains(SharedBrowser.defaultPort))
        let profile = BotSandbox(launchpadRoot: "/tmp/x").profile()
        XCTAssertTrue(profile.contains("(deny network-outbound (remote ip \"localhost:\(SharedBrowser.defaultPort)\"))"))
    }
}

#if os(macOS)
import Darwin

final class DebugPortKernelTests: XCTestCase {
    /// The kernel refuses a sandboxed bot's connection to Chrome's debug port while a plain process can connect (macOS only).
    func testSandboxedBotsCantReachChromesDebugPort() throws {
        guard BotSandbox.available else { throw XCTSkip("sandbox-exec missing") }
        let probe = Process(); let said = Pipe()
        probe.executableURL = URL(fileURLWithPath: BotSandbox.tool)
        probe.arguments = ["-p", "(version 1)(allow default)", "/usr/bin/true"]
        probe.standardError = said
        try probe.run()
        let err = String(data: said.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        probe.waitUntilExit()
        if probe.terminationStatus != 0, err.contains("Operation not permitted") {
            throw XCTSkip("Already inside a sandbox (a bot is running the tests). Run from Terminal or CI.")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(SharedBrowser.defaultPort).bigEndian); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 4) == 0 else { throw XCTSkip("Port \(SharedBrowser.defaultPort) is in use (Chrome is probably running).") }
        func connects(sandboxed: Bool) -> Bool {
            let p = Process()
            let cmd = "/usr/bin/nc"; let args = ["-z", "-G", "2", "127.0.0.1", String(SharedBrowser.defaultPort)]
            if sandboxed {
                let w = BotSandbox(launchpadRoot: NSTemporaryDirectory() + "dp", home: NSHomeDirectory()).wrap(executable: URL(fileURLWithPath: cmd), arguments: args)
                p.executableURL = w.executable; p.arguments = w.arguments
            } else { p.executableURL = URL(fileURLWithPath: cmd); p.arguments = args }
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            return p.terminationStatus == 0
        }
        XCTAssertTrue(connects(sandboxed: false), "control: a plain process reaches it")
        XCTAssertFalse(connects(sandboxed: true), "a sandboxed bot must not")
    }
}
#endif
