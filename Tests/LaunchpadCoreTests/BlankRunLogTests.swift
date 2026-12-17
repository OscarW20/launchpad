import XCTest
@testable import LaunchpadCore

final class BlankRunLogTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("brl-\(UUID().uuidString)", isDirectory: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func report(_ n: Int, result: String? = #"{"type":"result","subtype":"success","num_turns":0,"result":""}"#) -> BlankReplyReport {
        BlankReplyReport(runId: "run-\(n)", chatId: "chat-1", botId: "frontend-5", origin: "your message", sessionId: "sess-\(n)", resumed: true,
                         startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: Date(timeIntervalSince1970: 1_800_000_002), queuedBehind: 0, resultLine: result)
    }

    func testEachBlankRunIsWrittenWhereTheGroupCanReadIt() throws {
        let url = try XCTUnwrap(BlankRunLog.append(report(1), workspace: dir))
        XCTAssertEqual(url.path, dir.appendingPathComponent("diagnostics/blank-runs.md").path)
        _ = BlankRunLog.append(report(2), workspace: dir)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("# Blank replies"))
        for n in [1, 2] { XCTAssertTrue(text.contains("run-\(n)") && text.contains("sess-\(n)")) }
        XCTAssertTrue(text.contains("frontend-5") && text.contains("resumed: yes") && text.contains("num_turns") && text.contains("origin: your message"), text)
    }

    func testKeysInTheEngineLineAreCutOut() throws {
        let key = "sk-ant-api03-" + String(repeating: "Ab3dE", count: 10)
        _ = BlankRunLog.append(report(1, result: "error Bearer \(key) and token \(key)"), workspace: dir)
        let text = try String(contentsOf: BlankRunLog.file(in: dir), encoding: .utf8)
        XCTAssertFalse(text.contains(key), text)
    }

    func testTheFileStaysSmallByDroppingTheOldestEntries() throws {
        let long = String(repeating: "x", count: 1400)
        for n in 0..<150 { _ = BlankRunLog.append(report(n, result: long), workspace: dir) }
        let text = try String(contentsOf: BlankRunLog.file(in: dir), encoding: .utf8)
        XCTAssertLessThanOrEqual(text.utf8.count, BlankRunLog.maxBytes)
        XCTAssertTrue(text.contains("run-149")); XCTAssertFalse(text.contains("run-0`"))
    }
}
