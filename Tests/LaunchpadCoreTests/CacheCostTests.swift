import XCTest
@testable import LaunchpadCore

/// What a bot's first turn costs. Measured with the real Claude Code (2.1.323) on 9 Dec 2026: the built-in prompt and tools are
/// about 15,000 tokens, written to the cache once and then read back; every connected app's tool definitions are sent in full
/// (about 270 tokens a tool) unless Claude Code is allowed to look them up on demand, which needs its ToolSearch tool.
final class CacheCostTests: XCTestCase {
    let dir = URL(fileURLWithPath: "/tmp/bot")

    private func args(lean: Bool, permission: PermissionLevel = .editWorkspace) -> [String] {
        var o = RunOptions()
        o.lean = lean
        o.manageConnectors = true
        return EngineCommand.claude(prompt: "hi", botDirectory: dir, model: nil, permission: permission, sessionId: nil, options: o).arguments
    }

    private func value(after flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    func testLeanRunsLetClaudeLookUpAppToolsInsteadOfSendingThemAll() {
        let tools = (value(after: "--tools", in: args(lean: true)) ?? "").components(separatedBy: ",")
        XCTAssertTrue(tools.contains("ToolSearch"))
        // Everything bots had before is still there.
        for t in ["Read", "Edit", "Write", "Bash", "Glob", "Grep", "WebFetch", "WebSearch", "TodoWrite", "Skill", "Task"] { XCTAssertTrue(tools.contains(t), t) }
    }

    func testAReadOnlyBotMayUseItToo() {
        let allowed = (value(after: "--allowedTools", in: args(lean: true, permission: .readOnly)) ?? "").components(separatedBy: ",")
        XCTAssertTrue(allowed.contains("ToolSearch"))
        XCTAssertFalse(allowed.contains("Write") || allowed.contains("Edit"), "still read only")
    }

    func testARunThatIsNotLeanLeavesTheToolListToClaude() {
        XCTAssertNil(value(after: "--tools", in: args(lean: false)), "Claude's own default list already includes ToolSearch")
    }

    // MARK: Background memory passes stay out of the way

    func testQuietPassesWaitAfterLaunchAndForRunningChats() {
        let launched = Date(timeIntervalSince1970: 1_000_000)
        let early = launched.addingTimeInterval(5 * 60), later = launched.addingTimeInterval(16 * 60)
        XCTAssertFalse(MemoryPassGate.allows(.quiet, now: early, launchedAt: launched, anyChatRunning: false), "not on top of the first task of the day")
        XCTAssertTrue(MemoryPassGate.allows(.quiet, now: later, launchedAt: launched, anyChatRunning: false))
        XCTAssertFalse(MemoryPassGate.allows(.quiet, now: later, launchedAt: launched, anyChatRunning: true), "nor while anything is working")
        // You asked for it (compact, new thread): only a running reply holds it.
        XCTAssertTrue(MemoryPassGate.allows(.requested, now: early, launchedAt: launched, anyChatRunning: false))
        XCTAssertFalse(MemoryPassGate.allows(.requested, now: early, launchedAt: launched, anyChatRunning: true))
    }
}
