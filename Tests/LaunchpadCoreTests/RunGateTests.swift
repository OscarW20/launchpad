import XCTest
@testable import LaunchpadCore

final class OrderLog: @unchecked Sendable {
    private let lock = NSLock(); private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

final class RunGateTests: XCTestCase {
    func testTwoRunsOfTheSameBotInTheSameChatNeverOverlapAndGoInOrder() async {
        let gate = RunGate(), key = RunGate.key(chatId: "c", botId: "frontend"), log = OrderLog()
        let first = await gate.acquire(key)
        XCTAssertEqual(first, 0)
        let second = Task { () -> Int in let n = await gate.acquire(key); log.add("second runs"); await gate.release(key); return n }
        let third = Task { () -> Int in try? await Task.sleep(nanoseconds: 50_000_000); let n = await gate.acquire(key); log.add("third runs"); await gate.release(key); return n }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(log.all, [], "nothing starts while the first holds it")
        log.add("first done"); await gate.release(key)
        let a = await second.value, b = await third.value
        XCTAssertEqual(log.all, ["first done", "second runs", "third runs"])
        XCTAssertEqual(a, 1); XCTAssertEqual(b, 2, "told how many were ahead")
        let busy = await gate.isBusy(key); XCTAssertFalse(busy)
    }

    func testDifferentBotsOrChatsDontWaitForEachOther() async {
        let gate = RunGate()
        let a = await gate.acquire(RunGate.key(chatId: "c", botId: "backend"))
        let b = await gate.acquire(RunGate.key(chatId: "c", botId: "frontend"))
        let c = await gate.acquire(RunGate.key(chatId: "d", botId: "backend"))
        XCTAssertEqual([a, b, c], [0, 0, 0])
    }

    func testABlankReplyReportHasTheFactsAndNoSecrets() {
        let start = Date(timeIntervalSince1970: 1000)
        let r = BlankReplyReport(runId: "r1", chatId: "c1", botId: "frontend-5", origin: "group: hand-off from lead-5", sessionId: "s-1", resumed: true,
                                 startedAt: start, endedAt: start.addingTimeInterval(2.4), queuedBehind: 1,
                                 resultLine: #"{"type":"result","subtype":"success","num_turns":0,"result":"","api":"Bearer abcdefghijklmnop1234","k":"sb_secret_abcdefghijkl"}"#)
        let line = r.logLine
        for must in ["bot=frontend-5", "chat=c1", "origin=group: hand-off from lead-5", "session=s-1", "resumed=true", "took=2.4s", "queuedBehind=1", "num_turns"] {
            XCTAssertTrue(line.contains(must), must)
        }
        XCTAssertFalse(line.contains("abcdefghijklmnop1234") || line.contains("sb_secret_abcdefghijkl"))
        XCTAssertTrue(BlankReplyReport(runId: "r", chatId: "c", botId: "b", origin: "o", sessionId: nil, resumed: false, startedAt: start, endedAt: start,
                                       queuedBehind: 0, resultLine: String(repeating: "x", count: 5000)).logLine.count < 1900)
    }

    func testTheParserKeepsTheRawLineOfABlankSuccessOnly() {
        let p = ClaudeStreamParser()
        _ = p.parse(line: #"{"type":"result","subtype":"success","is_error":false,"num_turns":0,"result":""}"#)
        XCTAssertNotNil(p.blankResultLine)
        let q = ClaudeStreamParser()
        _ = q.parse(line: #"{"type":"result","subtype":"success","is_error":false,"num_turns":2,"result":"Done."}"#)
        XCTAssertNil(q.blankResultLine)
    }

    func testGroupTurnsSayWhatStartedThem() {
        XCTAssertEqual(GroupTurnKind.member(handedOnBy: "lead-5").originNote, "group: hand-off from lead-5")
        XCTAssertEqual(GroupTurnKind.leadStart.originNote, "group: the lead's first turn")
    }
}
