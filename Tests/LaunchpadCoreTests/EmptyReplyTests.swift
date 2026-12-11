import XCTest
@testable import LaunchpadCore

final class EmptyReplyTests: XCTestCase {
    func bot(_ status: MessageStatus = .done) -> ChatMessage { ChatMessage(role: .bot, botId: "frontend", text: "", status: status) }

    func testABlankFinishedReplyIsDetectedAndExplained() {
        var m = bot()
        XCTAssertTrue(m.isBlankReply)
        XCTAssertTrue(m.explainIfBlank(botName: "Frontend"))
        XCTAssertTrue(m.text.contains("Frontend") && m.text.contains("without writing a reply"))
        XCTAssertFalse(m.isBlankReply, "now it has words")
        XCTAssertFalse(m.explainIfBlank(botName: "Frontend"), "nothing to do the second time")
    }

    func testTheNoteSaysWhyForStoppedAndFailed() {
        XCTAssertTrue(bot(.stopped).blankReplyNote(botName: "A").contains("stopped before"))
        XCTAssertTrue(bot(.failed).blankReplyNote(botName: "A").contains("stopped without"))
    }

    func testRepliesWithAnythingToShowAreLeftAlone() {
        var withText = bot(); withText.text = "Done."
        XCTAssertFalse(withText.isBlankReply)
        var spaces = bot(); spaces.text = "  \n "
        XCTAssertTrue(spaces.isBlankReply, "whitespace is nothing")
        var withSteps = bot(); withSteps.steps = [Step(id: "1", tool: "Read", title: "Read a file", status: .succeeded)]
        XCTAssertFalse(withSteps.isBlankReply)
        var withFailure = bot(.failed); withFailure.failure = RunFailure(kind: .unknown, message: "x")
        XCTAssertFalse(withFailure.isBlankReply)
        var withGif = bot(); withGif.gif = GifRef(url: "https://x/y.gif", width: 10, height: 10)
        XCTAssertFalse(withGif.isBlankReply)
        var withTodos = bot(); withTodos.todos = [TodoItem(id: "1", title: "a")]
        XCTAssertFalse(withTodos.isBlankReply)
    }

    func testStreamingDeletedAndUserMessagesAreNeverBlank() {
        XCTAssertFalse(bot(.streaming).isBlankReply)
        var deleted = bot(); deleted.deleted = true
        XCTAssertFalse(deleted.isBlankReply)
        XCTAssertFalse(ChatMessage(role: .user, text: "").isBlankReply)
    }
}

final class EmptyResultReasonTests: XCTestCase {
    func run(_ resultLine: String) -> ChatMessage {
        let p = ClaudeStreamParser(); var b = MessageBuilder(botId: "x")
        for e in p.parse(line: resultLine) { b.apply(e) }
        return b.message
    }
    func testAnEmptySuccessSaysWhyInsteadOfLeavingABlankBubble() {
        let m1 = run(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"max_tokens","result":"","total_cost_usd":0.1}"#)
        XCTAssertTrue(m1.text.contains("length limit"))
        let m2 = run(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"","permission_denials":[{"tool_name":"WebSearch"},{"tool_name":"WebSearch"}]}"#)
        XCTAssertTrue(m2.text.contains("2 tool requests were refused") && m2.text.contains("WebSearch"), m2.text)
        XCTAssertTrue(run(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"refusal","result":""}"#).text.contains("declined"))
        XCTAssertTrue(run(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"tool_use","result":""}"#).text.contains("waiting on a tool"))
    }
    func testNormalResultsAreUntouched() {
        XCTAssertEqual(run(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"Done."}"#).text, "Done.")
        XCTAssertEqual(run(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":""}"#).text, "", "no reason known: the app's blank-reply note takes over")
    }
}

final class StartExitTests: XCTestCase {
    func testAResultWithZeroTurnsSaysNothingRan() {
        let p = ClaudeStreamParser(); var b = MessageBuilder(botId: "x")
        for e in p.parse(line: #"{"type":"result","subtype":"success","is_error":false,"num_turns":0,"result":"","total_cost_usd":0}"#) { b.apply(e) }
        XCTAssertTrue(b.message.text.contains("0 turns"), b.message.text)
    }

    func testAnEngineThatExitsCleanlyWithNoResultIsAFailureNotAFinishedReply() {
        // The runner finishes only when the parser saw the end of the turn; a stream with no result line never does.
        let p = ClaudeStreamParser()
        _ = p.parse(line: #"{"type":"system","subtype":"init","session_id":"s"}"#)
        XCTAssertFalse(p.isComplete)
    }
}
