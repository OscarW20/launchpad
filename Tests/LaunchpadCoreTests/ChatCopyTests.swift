import XCTest
@testable import LaunchpadCore

final class ChatCopyTests: XCTestCase {
    let utc = TimeZone(identifier: "UTC")!
    let locale = Locale(identifier: "en_GB")

    func msg(_ id: String, _ role: MessageRole, _ text: String, at t: TimeInterval = 0) -> ChatMessage {
        var m = ChatMessage(role: role, botId: role == .bot ? "b" : nil, text: text)
        m.id = id
        m.createdAt = Date(timeIntervalSince1970: t)
        return m
    }
    func name(_ m: ChatMessage) -> String { m.role == .user ? "You" : "Planner" }
    func copy(_ list: [ChatMessage], from: String? = nil) -> String {
        ChatCopy.markdown(messages: list, startingAt: from, name: name, locale: locale, timeZone: utc)
    }

    func testOneEntryPerMessageWithNameTimeAndText() {
        let out = copy([msg("1", .user, "Hi"), msg("2", .bot, "Line one\n\nLine two\n- a\n- b", at: 3600)])
        XCTAssertTrue(out.hasPrefix("You ("), out)
        XCTAssertTrue(out.contains("):\nHi\n\nPlanner ("), out)
        XCTAssertTrue(out.hasSuffix("):\nLine one\n\nLine two\n- a\n- b"), "the bot's markdown is kept as written")
        XCTAssertTrue(out.contains("1970"))
    }

    func testAttachmentsAreFileNames() {
        var m = msg("1", .user, "See this")
        m.attachments = ["/Users/x/Inbox/spec.pdf", "/tmp/shot.png"]
        XCTAssertTrue(copy([m]).hasSuffix("See this\nAttachments: spec.pdf, shot.png"))
        var only = msg("2", .user, "")
        only.attachments = ["/a/b.txt"]
        XCTAssertTrue(copy([only]).hasSuffix("):\nAttachments: b.txt"))
    }

    func testDeletedAndEmptyAreSkipped() {
        var gone = msg("2", .bot, "secret"); gone.deleted = true
        let out = copy([msg("1", .user, "a"), gone, msg("3", .bot, "  \n "), msg("4", .bot, "b")])
        XCTAssertFalse(out.contains("secret"))
        XCTAssertEqual(out.components(separatedBy: "):\n").count - 1, 2)
    }

    func testFromHereDownStartsAtThatMessage() {
        let list = [msg("1", .user, "first"), msg("2", .bot, "second"), msg("3", .user, "third")]
        let out = copy(list, from: "2")
        XCTAssertFalse(out.contains("first")); XCTAssertTrue(out.contains("second")); XCTAssertTrue(out.contains("third"))
        XCTAssertEqual(copy(list, from: "nope"), "")
        XCTAssertEqual(copy([]), "")
    }
}
