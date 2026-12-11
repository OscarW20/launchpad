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
