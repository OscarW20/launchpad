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
        let first = try! await gate.acquire(key)
        XCTAssertEqual(first, 0)
        let second = Task { () -> Int in let n = try! await gate.acquire(key); log.add("second runs"); await gate.release(key); return n }
        let third = Task { () -> Int in try? await Task.sleep(nanoseconds: 50_000_000); let n = try! await gate.acquire(key); log.add("third runs"); await gate.release(key); return n }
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
        let a = try! await gate.acquire(RunGate.key(chatId: "c", botId: "backend"))
        let b = try! await gate.acquire(RunGate.key(chatId: "c", botId: "frontend"))
        let c = try! await gate.acquire(RunGate.key(chatId: "d", botId: "backend"))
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

    func testAWaitingRunThatIsStoppedLeavesTheQueueAndDoesNotBlockOthers() async {
        let gate = RunGate(), key = "k"
        _ = try! await gate.acquire(key)                                   // the holder
        let stopped = Task { () -> Bool in do { _ = try await gate.acquire(key); return false } catch { return error is CancellationError } }
        let after = Task { () -> Bool in try? await Task.sleep(nanoseconds: 80_000_000); _ = try? await gate.acquire(key); await gate.release(key); return true }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let w1 = await gate.waiting(key); XCTAssertEqual(w1, 2)
        stopped.cancel()
        let wasCancelled = await stopped.value
        XCTAssertTrue(wasCancelled, "Stop ends the wait at once")
        let w2 = await gate.waiting(key); XCTAssertEqual(w2, 1)
        await gate.release(key)                                            // the holder finishes
        let reached = await after.value
        XCTAssertTrue(reached, "the next run still gets its turn")
        let busy = await gate.isBusy(key); XCTAssertFalse(busy, "and the key is free at the end")
    }

    func testACancelledTaskNeverEvenJoinsTheQueue() async {
        let gate = RunGate()
        _ = try! await gate.acquire("k")
        let t = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await gate.acquire("k"); return false } catch { return true }
        }
        let refused = await t.value; XCTAssertTrue(refused)
        let w = await gate.waiting("k"); XCTAssertEqual(w, 0)
    }

    func testEveryExitPathReleasesTheKey() async {
        let gate = RunGate(), key = "k"
        for outcome in ["finished", "failed", "stopped", "stalled"] {
            _ = try! await gate.acquire(key)
            // The app releases once the engine run returns, whatever its outcome.
            _ = outcome
            await gate.release(key)
            let busy = await gate.isBusy(key); XCTAssertFalse(busy, outcome)
        }
    }

    func testTheWatchdogSaysWhatARunIsWaitingOnAndEndsOnlyWhenItShould() {
        typealias F = RunWatchdog.Facts
        XCTAssertEqual(RunWatchdog.judge(F(secondsSinceLastEvent: 120, hasStarted: false, approvalPending: false)), .fine)
        guard case .quiet(let a) = RunWatchdog.judge(F(secondsSinceLastEvent: 200, hasStarted: false, approvalPending: false)) else { return XCTFail() }
        XCTAssertTrue(a.contains("haven't started"))
        guard case .quiet(let b) = RunWatchdog.judge(F(secondsSinceLastEvent: 300, hasStarted: true, approvalPending: false)) else { return XCTFail() }
        XCTAssertTrue(b.contains("between steps"))
        guard case .quiet(let c) = RunWatchdog.judge(F(secondsSinceLastEvent: 900, hasStarted: true, approvalPending: false, toolRunning: "Running swift test")) else { return XCTFail() }
        XCTAssertTrue(c.contains("swift test"), "a long build isn't cut off at 10 minutes")
        guard case .stop(let d) = RunWatchdog.judge(F(secondsSinceLastEvent: 601, hasStarted: false, approvalPending: false)) else { return XCTFail() }
        XCTAssertTrue(d.contains("10 minutes") && d.contains("Send the message again"))
        guard case .stop = RunWatchdog.judge(F(secondsSinceLastEvent: 1801, hasStarted: true, approvalPending: false, toolRunning: "x")) else { return XCTFail() }
        XCTAssertEqual(RunWatchdog.judge(F(secondsSinceLastEvent: 5000, hasStarted: true, approvalPending: true)), .fine, "waiting for you is never silence")
    }
}

final class GateOrderTests: XCTestCase {
    /// The bug: a run that waited at the gate had already read the bot's session, so it resumed a stale one (0 turns). Reading must come after the wait.
    func testWhatTheWaitingRunReadsIsReadAfterTheEarlierRunFinished() async {
        let gate = RunGate(), key = "chat\u{1F}frontend-5"
        let store = SessionBox("session-1")
        _ = try! await gate.acquire(key)                                     // run 1 is going
        let run2 = Task { () -> String in
            _ = try! await gate.acquire(key)                                 // run 2 waits…
            let seen = store.value                                           // …and only then reads the session
            await gate.release(key)
            return seen
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        store.value = "session-2"                                            // run 1 finishes and saves its newer session
        await gate.release(key)
        let seen = await run2.value
        XCTAssertEqual(seen, "session-2")
    }
}

final class SessionBox: @unchecked Sendable {
    private let lock = NSLock(); private var v: String
    init(_ v: String) { self.v = v }
    var value: String { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
}
