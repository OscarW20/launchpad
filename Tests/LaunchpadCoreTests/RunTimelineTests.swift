import XCTest
@testable import LaunchpadCore

final class RunTimelineTests: XCTestCase {
    let t = Date(timeIntervalSince1970: 1_000_000)
    func at(_ s: Double) -> Date { t.addingTimeInterval(s) }

    func testTheTimelineShowsPhasesFirstEventStepsAndGaps() {
        var tl = RunTimeline(runId: "abcdef12-0000", bot: "frontend-5", start: t)
        tl.phase("setup", seconds: 0.2, now: at(0.2))
        tl.phase("undo snapshot", seconds: 41, now: at(41.5))
        tl.spawned(now: at(41.6))
        tl.event(.other, now: at(44))
        tl.event(.stepStarted(id: "1", title: "Checking the project history"), now: at(45))
        tl.event(.stepFinished(id: "1", failed: false), now: at(130))
        tl.event(.finished, now: at(131))
        let all = tl.lines.joined(separator: "\n")
        XCTAssertTrue(all.contains("phase undo snapshot took 41.0s SLOW"), all)
        XCTAssertTrue(all.contains("first event after 2.4s"))
        XCTAssertTrue(all.contains("step end: Checking the project history took 85.0s SLOW"))
        XCTAssertFalse(all.contains("phase setup took 0.2s SLOW"))
        XCTAssertTrue(all.contains("abcdef12"))
    }

    func testASilentStretchIsNamed() {
        var tl = RunTimeline(runId: "r", bot: "b", start: t)
        tl.event(.other, now: at(1))
        let added = tl.event(.other, now: at(100))
        XCTAssertTrue(added.joined().contains("silent for 99s before this"), "\(added)")
    }

    func testAStepThatNeverEndsIsListedAsWhatItWaitsOn() {
        var tl = RunTimeline(runId: "r", bot: "b", start: t)
        tl.event(.stepStarted(id: "1", title: "Looking through the files"), now: at(1))
        let still = tl.stillRunning(now: at(400))
        XCTAssertEqual(still.count, 1)
        XCTAssertTrue(still[0].contains("Looking through the files") && still[0].contains("399s"), still[0])
    }

    func testAnEngineThatNeverSendsAnythingHasOnlyItsPhases() {
        var tl = RunTimeline(runId: "r", bot: "b", start: t)
        tl.phase("setup", seconds: 0.1, now: at(0.1)); tl.spawned(now: at(0.2))
        XCTAssertFalse(tl.lines.joined().contains("first event"))
    }
}
