import XCTest
@testable import LaunchpadCore

/// `post_image` and pictures on `ask_user` options: which files bots may show, and what the tools record.
final class ChatImageTests: XCTestCase {
    var paths: LaunchpadPaths!
    let fm = FileManager.default

    override func setUpWithError() throws {
        paths = LaunchpadPaths(root: fm.temporaryDirectory.appendingPathComponent("lp-img-\(UUID().uuidString)"))
        try paths.ensureStructure()
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: paths.root) }

    func file(_ relative: String, in base: URL, bytes: Int = 8) throws -> String {
        let url = base.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x89, count: bytes).write(to: url)
        return url.path
    }

    var bot: URL { paths.botDir("designer") }
    var group: URL { paths.groups.appendingPathComponent("team", isDirectory: true) }

    func testRootsAreTheBotAndItsGroup() {
        XCTAssertEqual(ChatImages.roots(for: "designer", groupId: nil, paths: paths), [bot.path])
        XCTAssertEqual(ChatImages.roots(for: "designer", groupId: "team", paths: paths), [bot.path, group.path])
    }

    func testPicturesInsideTheBotsFoldersPass() throws {
        let roots = ChatImages.roots(for: "designer", groupId: "team", paths: paths)
        for name in ["a.png", "b.JPG", "c.jpeg", "d.webp", "e.gif"] {
            XCTAssertNil(ChatImages.problem(with: try file("workspace/\(name)", in: bot), roots: roots), name)
        }
        XCTAssertNil(ChatImages.problem(with: try file("workspace/mock.png", in: group), roots: roots), "the group's folder counts")
    }

    func testAnythingElseIsRefused() throws {
        let roots = ChatImages.roots(for: "designer", groupId: nil, paths: paths)
        let inside = try file("workspace/a.png", in: bot)
        XCTAssertNotNil(ChatImages.problem(with: try file("notes.txt", in: bot), roots: roots), "not an image")
        XCTAssertNotNil(ChatImages.problem(with: try file("x.svg", in: bot), roots: roots), "svg can carry scripts")
        XCTAssertNotNil(ChatImages.problem(with: try file("secret.png", in: paths.root.appendingPathComponent("other-bot")), roots: roots), "another folder")
        XCTAssertNotNil(ChatImages.problem(with: try file("a.png", in: group), roots: roots), "a group the chat isn't in")
        XCTAssertNotNil(ChatImages.problem(with: try file(".ssh/id.png", in: bot), roots: roots), "a protected folder")
        XCTAssertNotNil(ChatImages.problem(with: try file(".launchpad/x.png", in: bot), roots: roots))
        XCTAssertNotNil(ChatImages.problem(with: "workspace/a.png", roots: roots), "must be a full path")
        XCTAssertNotNil(ChatImages.problem(with: "", roots: roots))
        XCTAssertNotNil(ChatImages.problem(with: bot.appendingPathComponent("workspace/missing.png").path, roots: roots))
        XCTAssertNotNil(ChatImages.problem(with: bot.appendingPathComponent("workspace").path + ".png", roots: roots))
        // A link inside the folder that points outside it is followed, so it can't be used to reach other files.
        let outside = try file("outside.png", in: paths.root.appendingPathComponent("elsewhere"))
        let link = bot.appendingPathComponent("workspace/link.png")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: outside)
        XCTAssertNotNil(ChatImages.problem(with: link.path, roots: roots))
        XCTAssertNil(ChatImages.problem(with: inside, roots: roots))
        // A path that climbs out with ..
        XCTAssertNotNil(ChatImages.problem(with: bot.path + "/workspace/../../other-bot/secret.png", roots: roots))
    }

    func testBigFilesAreRefused() throws {
        let roots = [bot.path]
        let big = try file("workspace/big.png", in: bot, bytes: ChatImages.maxBytes + 1)
        XCTAssertNotNil(ChatImages.problem(with: big, roots: roots))
    }

    func testFittedSizeShrinksButNeverEnlarges() {
        XCTAssertEqual(ChatImages.fittedSize(width: 1000, height: 500).width, 1000)
        let big = ChatImages.fittedSize(width: 4000, height: 2000)
        XCTAssertEqual(big.width, 2000); XCTAssertEqual(big.height, 1000)
        let tall = ChatImages.fittedSize(width: 1000, height: 5000)
        XCTAssertEqual(tall.height, 2000); XCTAssertEqual(tall.width, 400)
    }

    func testCaptionsAreTrimmedAndCapped() {
        XCTAssertNil(ChatImages.cleanCaption("  \n "))
        XCTAssertEqual(ChatImages.cleanCaption("  Option A "), "Option A")
        XCTAssertEqual(ChatImages.cleanCaption(String(repeating: "x", count: 900))?.count, ChatImages.maxCaption)
    }

    // MARK: The tools

    func server(_ botId: String = "designer", group: Bool = false) throws -> (ChatToolsServer, ChatToolsRun) {
        let chat = group ? ChatMeta(id: "c1", title: "#team", kind: .group, groupId: "team") : ChatMeta(id: "c1", title: "Designer", kind: .bot, botId: botId)
        let run = ChatToolsRun(runId: "RUN-IMG", chat: chat, bot: Bot(id: botId, name: "Designer"), paths: paths)
        try run.prepare()
        return (ChatToolsServer(config: run.config), run)
    }
    func call(_ s: ChatToolsServer, _ name: String, _ args: [String: Any]) throws -> (String, Bool) { s.call(name, args) }
    func actions(_ run: ChatToolsRun) -> [ChatAction] { ChatActionReader(url: run.actionsFile).readNew() }

    func testPostImageRecordsThePathAndCaption() throws {
        let (s, run) = try server()
        let png = try file("workspace/mock.png", in: bot)
        let (text, err) = s.call("post_image", ["path": png, "caption": "  Option A  "])
        XCTAssertFalse(err, text)
        let a = try XCTUnwrap(actions(run).first)
        XCTAssertEqual(a.tool, .postImage); XCTAssertEqual(a.path, png); XCTAssertEqual(a.message, "Option A")
    }

    func testPostImageRefusesFilesOutsideItsFolders() throws {
        let (s, run) = try server()
        let outside = try file("x.png", in: paths.root.appendingPathComponent("other-bot"))
        let (text, err) = s.call("post_image", ["path": outside])
        XCTAssertTrue(err); XCTAssertTrue(text.contains("outside your folders"))
        XCTAssertTrue(s.call("post_image", [:]).1)
        XCTAssertTrue(actions(run).isEmpty, "nothing was recorded")
    }

    func testAGroupBotMayShowFromTheGroupFolder() throws {
        let (s, run) = try server(group: true)
        XCTAssertFalse(s.call("post_image", ["path": try file("workspace/designs/a.png", in: group)]).1)
        XCTAssertEqual(actions(run).count, 1)
        let (alone, _) = try server()
        XCTAssertTrue(alone.call("post_image", ["path": try file("workspace/b.png", in: group)]).1, "a one-to-one chat has no group folder")
    }

    func testOptionPicturesTravelWithTheQuestion() throws {
        let (s, run) = try server()
        let a = try file("workspace/a.png", in: bot), b = try file("workspace/b.png", in: bot)
        let (text, err) = s.call("ask_user", ["questions": [["question": "Which?", "options": ["A", "B"], "images": [a, b]]]])
        XCTAssertFalse(err, text)
        let item = try XCTUnwrap(actions(run).first?.questions?.first)
        XCTAssertEqual(item.optionImages, [a, b]); XCTAssertTrue(item.hasImages)
        XCTAssertEqual(item.image(at: 1), b); XCTAssertNil(item.image(at: 2))
    }

    func testOptionPicturesArePaddedAndOptional() throws {
        let (s, run) = try server()
        let a = try file("workspace/a.png", in: bot)
        _ = s.call("ask_user", ["questions": [["question": "Which?", "options": ["A", "B", "C"], "images": [a]]]])
        _ = s.call("ask_user", ["questions": [["question": "Plain?", "options": ["Yes", "No"]]]])
        let all = actions(run).compactMap { $0.questions?.first }
        XCTAssertEqual(all[0].optionImages, [a, "", ""]); XCTAssertNil(all[0].image(at: 1))
        XCTAssertNil(all[1].optionImages); XCTAssertFalse(all[1].hasImages)
    }

    func testAnOptionPictureOutsideItsFoldersFailsTheWholeQuestion() throws {
        let (s, run) = try server()
        let outside = try file("x.png", in: paths.root.appendingPathComponent("other-bot"))
        let (text, err) = s.call("ask_user", ["questions": [["question": "Which?", "options": ["A", "B"], "images": [outside, ""]]]])
        XCTAssertTrue(err); XCTAssertTrue(text.contains("outside your folders"))
        XCTAssertTrue(actions(run).isEmpty)
    }

    func testTheToolIsListedAndTheQuestionSchemaHasImages() throws {
        XCTAssertTrue(ChatToolsServer.toolNames.contains("post_image"))
        let tools = ChatToolsServer.tools(simulator: false)
        XCTAssertTrue(tools.contains { $0["name"] as? String == "post_image" })
        let ask = try XCTUnwrap(tools.first { $0["name"] as? String == "ask_user" })
        let questions = (((ask["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["questions"] as? [String: Any])
        let props = ((questions?["items"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
        XCTAssertNotNil(props["images"])
    }

    func testConfigCarriesTheFoldersThroughFlags() {
        let c = ChatToolsConfig(botId: "d", imageRoots: ["/a/b", "/c"])
        XCTAssertEqual(ChatToolsConfig.from(arguments: c.arguments, environment: [:]).imageRoots, ["/a/b", "/c"])
        XCTAssertTrue(ChatToolsConfig().imageRoots.isEmpty)
    }

    // MARK: Showing it

    func testAppliedPostsAndOldCardsDecode() throws {
        var r = ChatActionApplier.apply([ChatAction(tool: .postImage, message: "A", path: "/x/a.png"), ChatAction(tool: .postImage, message: nil, path: "/x/b.png")],
                                        extras: ChatReplyExtras(), history: [], botId: "designer", planWait: 0)
        XCTAssertEqual(r.extras.images, [ChatImage(path: "/x/a.png", caption: "A"), ChatImage(path: "/x/b.png", caption: nil)])
        var m = ChatMessage(role: .bot, botId: "designer", text: "")
        r.extras.merge(into: &m)
        XCTAssertEqual(m.images?.count, 2)
        XCTAssertFalse(m.isBlankReply, "a picture is something to show")
        // Questions saved before pictures existed still decode.
        let old = Data(#"{"text":"Q","options":["A","B"],"multi":false}"#.utf8)
        let item = try JSONDecoder().decode(QuestionCard.Item.self, from: old)
        XCTAssertNil(item.optionImages)
    }
}
