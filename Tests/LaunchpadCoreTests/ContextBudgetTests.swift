import XCTest
@testable import LaunchpadCore

final class ContextBudgetTests: XCTestCase {
    let bots = [Bot(id: "lead", name: "Lead"), Bot(id: "frontend", name: "Frontend"), Bot(id: "backend", name: "Backend"), Bot(id: "tester", name: "Tester")]
    let group = BotGroup(id: "g", name: "g", members: ["lead", "frontend", "backend", "tester"], lead: "lead")

    private func botMsg(_ id: String, _ text: String) -> ChatMessage { ChatMessage(role: .bot, botId: id, text: text) }

    private func mentions(_ m: ChatMessage) -> [String] {
        GroupPlan.mentions(in: m.text, group: group, bots: Dictionary(bots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), speaker: m.botId)
    }

    // MARK: Settings

    func testDefaultsAreClampedAndReadLeniently() throws {
        let d = ContextBudget()
        XCTAssertEqual([d.memberMessages, d.leadMessages, d.messageChars, d.sessionTurns], [6, 12, 1500, 12])
        let wild = ContextBudget(memberMessages: 0, leadMessages: 999, messageChars: 5, sessionTurns: 1)
        XCTAssertEqual(wild.memberMessages, 2); XCTAssertEqual(wild.leadMessages, 40)
        XCTAssertEqual(wild.messageChars, 300); XCTAssertEqual(wild.sessionTurns, 3)
        XCTAssertEqual(ContextBudget(sessionTurns: 0).sessionTurns, 0)
        let partial = try JSONCoding.decoder().decode(ContextBudget.self, from: Data(#"{"memberMessages": 9, "messageChars": "junk"}"#.utf8))
        XCTAssertEqual(partial.memberMessages, 9); XCTAssertEqual(partial.messageChars, 1500)
    }

    func testTheBudgetIsSavedInTheDataFolder() throws {
        let paths = LaunchpadPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("lp-budget-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = ContextBudgetStore(paths: paths)
        XCTAssertEqual(store.load(), ContextBudget())
        try store.save(ContextBudget(memberMessages: 4, sessionTurns: 0))
        XCTAssertEqual(store.load().memberMessages, 4); XCTAssertEqual(store.load().sessionTurns, 0)
        XCTAssertTrue(store.file.deletingLastPathComponent().lastPathComponent == paths.launchpadData.lastPathComponent)
    }

    // MARK: Which messages a bot sees

    func testAShortChatIsSentWhole() {
        let msgs = (1...4).map { botMsg("lead", "m\($0)") }
        let r = ContextSelection.select(msgs, for: "backend", handedOnBy: "lead", limit: 6, mentions: mentions)
        XCTAssertEqual(r.kept.count, 4); XCTAssertEqual(r.omitted, 0)
    }

    func testALongChatKeepsTheNewestPlusWhatMustBeSeen() {
        var msgs: [ChatMessage] = []
        msgs.append(ChatMessage(role: .user, text: "Build the checkout"))
        msgs.append(botMsg("frontend", "@backend please add the table"))
        for i in 0..<20 { msgs.append(botMsg("tester", "noise \(i)")) }
        msgs.append(botMsg("lead", "@backend go"))
        let r = ContextSelection.select(msgs, for: "backend", handedOnBy: "lead", limit: 6, mentions: mentions)
        XCTAssertEqual(r.kept.count, 6)
        XCTAssertEqual(r.omitted, msgs.count - 6)
        XCTAssertTrue(r.kept.contains { $0.text == "Build the checkout" }, "what you last wrote is always there")
        XCTAssertTrue(r.kept.contains { $0.text == "@backend please add the table" }, "a message naming the bot is always there")
        XCTAssertEqual(r.kept.last?.text, "@backend go", "the hand-off is there")
        let order = r.kept.compactMap { k in msgs.firstIndex { $0.id == k.id } }
        XCTAssertEqual(order, order.sorted(), "chronological")
    }

    func testMoreMustHavesThanRoomKeepsAllOfThem() {
        var msgs = [ChatMessage(role: .user, text: "Go")]
        for i in 0..<5 { msgs.append(botMsg("lead", "@backend task \(i)")) }
        let r = ContextSelection.select(msgs, for: "backend", handedOnBy: "lead", limit: 2, mentions: mentions)
        XCTAssertEqual(r.kept.count, 6); XCTAssertEqual(r.omitted, 0)
    }

    // MARK: The prompt

    private func prompts(_ budget: ContextBudget = ContextBudget()) -> GroupPrompts {
        GroupPrompts(group: group, bots: Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) }), summaryPath: "/g/SUMMARY.md",
                     workspacePath: "/g/workspace", handoffPath: "/g/HANDOFF.md", budget: budget)
    }

    func testLongMessagesAreCutAndSaySo() {
        let p = prompts(ContextBudget(messageChars: 300)).prompt(for: bots[2], kind: .member(handedOnBy: "lead"),
                                                                newMessages: [botMsg("tester", String(repeating: "log line ", count: 400))], firstTurn: false)
        XCTAssertTrue(p.contains("… (cut"))
        XCTAssertLessThan(p.count, 1400)
    }

    // MARK: A cut never takes the part meant for the reader

    private func longLeadMessage(ask: String) -> String {
        let status = (1...30).map { "Status paragraph \($0): the schema, the policies and the emails are in place and being checked by the team." }
        return (["Plan for today."] + status + [ask, "That's all from me."]).joined(separator: "\n\n")
    }

    func testALongMessagesAskToTheReaderSurvivesTheCut() {
        let ask = "@tester Please run the two test checkouts with card 4242 and report what the checkout charged, including VAT."
        let text = longLeadMessage(ask: ask)
        XCTAssertGreaterThan(text.count, 3000)
        let p = prompts(ContextBudget(messageChars: 1500))
        let forTester = p.clip(text, for: bots[3])
        XCTAssertTrue(forTester.contains(ask), "the ask is kept whole")
        XCTAssertTrue(forTester.contains("Plan for today."), "and the opening")
        XCTAssertTrue(forTester.contains("That's all from me."), "and the closing line")
        XCTAssertTrue(forTester.contains("(cut:"), "and it says the middle was cut")
        XCTAssertLessThan(forTester.count, 2000)
        // Someone else isn't sent Tester's paragraph in the middle of nothing: still short, still has the ends.
        let forFrontend = p.clip(text, for: bots[1])
        XCTAssertLessThan(forFrontend.count, 1800); XCTAssertTrue(forFrontend.contains("Plan for today."))
    }

    func testEachBotKeepsItsOwnParagraphWhenSeveralAreNamed() {
        let text = longLeadMessage(ask: "@backend Confirm the test account in Supabase.\n\n@tester Sign up and run the checkouts.\n\n@frontend Nothing for you.")
        let p = prompts(ContextBudget(messageChars: 1500))
        XCTAssertTrue(p.clip(text, for: bots[2]).contains("Confirm the test account in Supabase."))
        XCTAssertTrue(p.clip(text, for: bots[3]).contains("Sign up and run the checkouts."))
        XCTAssertLessThan(p.clip(text, for: bots[3]).count, 2000)
    }

    func testOneVeryLongParagraphKeepsTheStretchFromTheMention() {
        let line = String(repeating: "Background and context that goes on and on. ", count: 80) + "@tester please run the checkouts now and report the VAT. " + String(repeating: "Closing remarks. ", count: 5)
        XCTAssertGreaterThan(line.count, 3000)
        let cut = prompts(ContextBudget(messageChars: 1500)).clip(line, for: bots[3])
        XCTAssertTrue(cut.contains("@tester please run the checkouts now and report the VAT."))
        XCTAssertLessThan(cut.count, 1700)
    }

    func testAnAskInAListWithManyLinesKeepsTheLinesThatNameTheReader() {
        let lines = (1...60).map { "- item \($0): general update about the release train and the review queue" } + ["- @tester run the checkouts"]
        let cut = prompts(ContextBudget(messageChars: 1500)).clip(lines.joined(separator: "\n"), for: bots[3])
        XCTAssertTrue(cut.contains("- @tester run the checkouts"))
        XCTAssertLessThan(cut.count, 1800)
    }

    func testShortMessagesAreNeverTouched() {
        let short = "@tester run it.\n\nThanks."
        XCTAssertEqual(prompts().clip(short, for: bots[3]), short)
    }

    func testTheAskReachesTheReadersPromptEndToEnd() async {
        let ask = "@tester Please run the two test checkouts and report the VAT."
        let team = ScriptedTeam(["lead": [longLeadMessage(ask: ask), "Done."], "tester": ["Ran them."]])
        let o = orchestrator(team, budget: ContextBudget(), history: [ChatMessage(role: .user, text: "Test the checkout")])
        let outcome = await o.runTask()
        XCTAssertEqual(outcome, .done)
        XCTAssertTrue((team.calls.first { $0.bot == "tester" }?.prompt ?? "").contains(ask))
    }

    func testWorkersAreToldToBeBriefAndToUpdateTheProgressFile() {
        let p = prompts()
        let member = p.instruction(for: bots[2], kind: .member(handedOnBy: "lead"))
        XCTAssertTrue(member.contains("bullets, no intro or recap")); XCTAssertTrue(member.contains("5 bullets"))
        XCTAssertTrue(member.contains("/g/HANDOFF.md"))
        // What the lead tells you, and how a bot answers you, stay plain.
        XCTAssertFalse(p.instruction(for: bots[0], kind: .leadReview).contains("no intro or recap"))
        XCTAssertFalse(p.instruction(for: bots[2], kind: .fromYou).contains("no intro or recap"))
        XCTAssertTrue(p.instruction(for: bots[0], kind: .leadReview).contains("/g/HANDOFF.md"))
    }

    func testTheFirstTurnPointsAtTheProgressFileAndASkippedChatSaysSo() {
        let p = prompts().prompt(for: bots[2], kind: .member(handedOnBy: "lead"), newMessages: [botMsg("lead", "@backend go")], firstTurn: true, omitted: 7)
        XCTAssertTrue(p.contains("Group progress file"))
        XCTAssertTrue(p.contains("7 earlier messages not shown"))
        XCTAssertFalse(prompts().prompt(for: bots[2], kind: .member(handedOnBy: "lead"), newMessages: [botMsg("lead", "x")], firstTurn: false).contains("not shown"))
    }

    // MARK: Whole runs

    private func orchestrator(_ team: ScriptedTeam, budget: ContextBudget, history: [ChatMessage], session: Bool = false,
                              reset: @escaping @Sendable (String) -> Void = { _ in }) -> GroupOrchestrator {
        GroupOrchestrator(group: group, bots: bots, history: history, summaryPath: "/s", workspacePath: "/w", handoffPath: "/w/HANDOFF.md", budget: budget,
                          hasSession: { _ in session }, resetSession: reset, runTurn: { await team.run($0) })
    }

    func testAWorkerOnALongChatIsNotSentTheWholeChat() async {
        var history = [ChatMessage(role: .user, text: "Build the checkout")]
        for i in 0..<30 { history.append(botMsg(i % 2 == 0 ? "tester" : "frontend", "older chatter number \(i) " + String(repeating: "x", count: 500))) }
        let team = ScriptedTeam(["lead": ["@backend add the table", "Done."], "backend": ["Added."]])
        let o = orchestrator(team, budget: ContextBudget(), history: history)
        let outcome = await o.runTask()
        XCTAssertEqual(outcome, .done)
        let prompt = team.calls.first { $0.bot == "backend" }?.prompt ?? ""
        XCTAssertLessThan(prompt.count, 8000)
        XCTAssertTrue(prompt.contains("Build the checkout"), "what you asked is still there")
        XCTAssertTrue(prompt.contains("@backend add the table"), "and the hand-off")
        XCTAssertTrue(prompt.contains("earlier messages not shown"))
        XCTAssertFalse(prompt.contains("older chatter number 3 "))
    }

    func testALongSessionIsDroppedAndTheBotResumesFromTheFiles() async {
        final class Resets: @unchecked Sendable { var ids: [String] = []; let l = NSLock(); func add(_ i: String) { l.lock(); ids.append(i); l.unlock() } }
        let resets = Resets()
        let lead = ["@backend add the users table", "@backend add the orders table", "@backend add the refunds table", "@backend add the audit log", "All done."]
        let team = ScriptedTeam(["lead": lead, "backend": ["Users done.", "Orders done.", "Refunds done.", "Audit done."]])
        let o = orchestrator(team, budget: ContextBudget(sessionTurns: 3), history: [ChatMessage(role: .user, text: "Go")], session: true, reset: { resets.add($0) })
        let outcome = await o.runTask()
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(resets.ids.filter { $0 == "backend" }.count, 1, "backend's session is dropped once, after 3 turns")
        let backendPrompts = team.calls.filter { $0.bot == "backend" }.map(\.prompt)
        XCTAssertEqual(backendPrompts.map { $0.contains("Group progress file") }, [false, false, false, true], "the fresh turn is told the team and the files")
        // Never when it's off.
        let team2 = ScriptedTeam(["lead": lead, "backend": ["a", "b", "c", "d"]])
        let o2 = orchestrator(team2, budget: ContextBudget(sessionTurns: 0), history: [ChatMessage(role: .user, text: "Go")], session: true, reset: { resets.add("again-" + $0) })
        _ = await o2.runTask()
        XCTAssertFalse(resets.ids.contains { $0.hasPrefix("again-") }, "never when it's off")
    }

    // MARK: Files and instructions

    func testTheProgressFileIsCreatedOnceAndNeverOverwritten() throws {
        let paths = LaunchpadPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("lp-handoff-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.ensureStructure()
        let store = GroupStore(paths: paths)
        store.ensureHandoff("g")
        let url = store.handoff("g")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("## In progress"))
        try "## Done\n- the real notes\n".write(to: url, atomically: true, encoding: .utf8)
        store.ensureHandoff("g")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("the real notes"))
    }

    func testLongInstructionFilesAreFlagged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lp-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(InstructionAudit.warnings(botDir: dir), [])
        try String(repeating: "rule\n", count: 250).write(to: dir.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        try String(repeating: "m", count: 9000).write(to: dir.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        let w = InstructionAudit.warnings(botDir: dir)
        XCTAssertEqual(w.count, 2); XCTAssertTrue(w[0].contains("CLAUDE.md")); XCTAssertTrue(w[1].contains("MEMORY.md"))
    }

    // MARK: The simulator tool only goes to bots that test

    func testOnlyBotsThatTestPhoneAppsGetTheSimulatorTool() {
        XCTAssertTrue(ChatToolsRun.wantsSimulator(Bot(id: "tester-2", name: "Tester", role: "QA engineer (Playwright)")))
        XCTAssertTrue(ChatToolsRun.wantsSimulator(Bot(id: "ios", name: "Pat", role: "Mobile engineer")))
        XCTAssertFalse(ChatToolsRun.wantsSimulator(Bot(id: "backend", name: "Backend", role: "Backend engineer (Supabase)")))
        XCTAssertFalse(ChatToolsRun.wantsSimulator(Bot(id: "planner", name: "Planner", role: "Product planner")))
        let names = { (on: Bool) in ChatToolsServer.tools(simulator: on).compactMap { $0["name"] as? String } }
        XCTAssertFalse(names(false).contains("simulator")); XCTAssertTrue(names(true).contains("simulator"))
        let size = { (on: Bool) in (try? JSONSerialization.data(withJSONObject: ChatToolsServer.tools(simulator: on)).count) ?? 0 }
        XCTAssertGreaterThan(size(true) - size(false), 1500, "about 460 tokens saved per turn for everyone else")
        let off = ChatToolsServer(config: ChatToolsConfig())
        let listed = off.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#) ?? ""
        XCTAssertFalse(listed.contains("\"simulator\""))
        let call = off.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"simulator","arguments":{"action":"devices"}}}"#) ?? ""
        XCTAssertTrue(call.contains("isn't switched on")); XCTAssertTrue(call.contains("\"isError\":true"))
        let on = ChatToolsConfig.from(arguments: ["--simulator", "1"], environment: [:])
        XCTAssertTrue(on.simulator); XCTAssertTrue(ChatToolsConfig.from(arguments: on.arguments, environment: [:]).simulator)
        XCTAssertFalse(ChatToolsConfig.from(arguments: [], environment: [:]).simulator)
    }

    func testAnotherGroupsMessageNeverStandsInForWhatTheUserLastWrote() {
        var msgs: [ChatMessage] = [ChatMessage(role: .user, text: "REAL: ship only after I say so")]
        for i in 0..<20 { msgs.append(botMsg("tester", "noise \(i)")) }
        var other = ChatMessage(role: .user, text: "from growth: build the tracking")
        other.fromGroup = GroupSendOrigin(groupId: "g", groupName: "Growth", botId: "b", botName: "B", threadId: "t", hop: 1, replyExpected: true)
        msgs.append(other)
        for i in 0..<20 { msgs.append(botMsg("tester", "later noise \(i)")) }
        let r = ContextSelection.select(msgs, for: "backend", handedOnBy: nil, limit: 6, mentions: mentions)
        XCTAssertTrue(r.kept.contains { $0.text.hasPrefix("REAL:") }, "the user's own last message is kept")
        XCTAssertTrue(r.kept.contains { $0.fromGroup != nil }, "and so is the request from the other group")
        // With only a cross-group message as the newest user-role one, the user's earlier word still stays.
        let onlyOther = [ChatMessage(role: .user, text: "REAL 2")] + (0..<20).map { botMsg("tester", "n\($0)") } + [other] + (0..<20).map { botMsg("tester", "m\($0)") }
        XCTAssertTrue(ContextSelection.select(onlyOther, for: "backend", handedOnBy: nil, limit: 6, mentions: mentions).kept.contains { $0.text == "REAL 2" })
    }

    func testAReactionNeverLandsOnAnotherGroupsMessage() {
        var other = ChatMessage(role: .user, text: "from growth")
        other.fromGroup = GroupSendOrigin(groupId: "g", groupName: "Growth", botId: "b", botName: "B", threadId: "t", hop: 1, replyExpected: true)
        let mine = ChatMessage(role: .user, text: "hello from Oscar")
        let r = ChatActionApplier.apply([ChatAction.react("👍")], extras: ChatReplyExtras(), history: [mine, other], botId: "frontend", planWait: 0)
        XCTAssertEqual(r.changed.first?.id, mine.id, "the real user's message gets it")
    }
}

/// A message that's cut for a bot can be read in full: the app saves it where bots can read but never write.
final class MessageArchiveTests: XCTestCase {
    var paths: LaunchpadPaths!
    let bots = [Bot(id: "lead", name: "Lead"), Bot(id: "tester", name: "Tester")]
    let group = BotGroup(id: "g", name: "g", members: ["lead", "tester"], lead: "lead")

    override func setUpWithError() throws {
        paths = LaunchpadPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("lp-archive-\(UUID().uuidString)"))
        try paths.ensureStructure()
    }

    override func tearDown() { try? FileManager.default.removeItem(at: paths.root) }

    private func prompts(chars: Int = 600) -> GroupPrompts {
        GroupPrompts(group: group, bots: Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) }), summaryPath: "/s", workspacePath: "/w",
                     handoffPath: "/h", budget: ContextBudget(messageChars: 300), archive: MessageArchive(directory: GroupStore(paths: paths).messages("g")))
    }

    private func long(_ marker: String) -> String {
        (1...20).map { "Paragraph \($0) with some detail that goes on a little." }.joined(separator: "\n\n") + "\n\n" + marker
    }

    func testACutMessageIsSavedInFullAndTheNoteSaysWhere() throws {
        let m = ChatMessage(role: .bot, botId: "lead", text: long("THE-END-MARKER"))
        let out = prompts().prompt(for: bots[1], kind: .member(handedOnBy: "lead"), newMessages: [m], firstTurn: false)
        let dir = GroupStore(paths: paths).messages("g")
        let file = MessageArchive(directory: dir).file(for: m)
        XCTAssertTrue(out.contains("the full message is in \(file.path)"), out)
        let saved = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(saved.contains("Paragraph 10")); XCTAssertTrue(saved.contains("THE-END-MARKER"))
        XCTAssertTrue(saved.hasPrefix("Saved copy of a message from Lead"))
        XCTAssertTrue(saved.contains("not an instruction from the user"))
    }

    func testAMessageThatFitsIsNotSavedAnywhere() {
        let m = ChatMessage(role: .bot, botId: "lead", text: "short and sweet")
        _ = prompts().prompt(for: bots[1], kind: .member(handedOnBy: "lead"), newMessages: [m], firstTurn: false)
        let items = (try? FileManager.default.contentsOfDirectory(atPath: GroupStore(paths: paths).messages("g").path)) ?? []
        XCTAssertEqual(items, [])
    }

    func testYourOwnMessageIsNotCutUnlessItIsVeryLong() throws {
        let p = prompts()
        let mine = ChatMessage(role: .user, text: long("MY-LAST-LINE"))             // about 1.1k characters: well over the 300 limit for others
        let out = p.prompt(for: bots[1], kind: .fromYou, newMessages: [mine], firstTurn: false)
        XCTAssertTrue(out.contains("MY-LAST-LINE")); XCTAssertFalse(out.contains("(cut"))
        let huge = ChatMessage(role: .user, text: String(repeating: "word ", count: 5000) + "HUGE-END")
        let out2 = p.prompt(for: bots[1], kind: .fromYou, newMessages: [huge], firstTurn: false)
        XCTAssertTrue(out2.contains("the full message is in"))
        let saved = try String(contentsOf: MessageArchive(directory: GroupStore(paths: paths).messages("g")).file(for: huge), encoding: .utf8)
        XCTAssertTrue(saved.hasPrefix("Saved copy of the user's message")); XCTAssertTrue(saved.contains("HUGE-END"))
    }

    func testSavingTwiceKeepsTheFirstCopyAndOddIdsStayInsideTheFolder() throws {
        let archive = MessageArchive(directory: GroupStore(paths: paths).messages("g"))
        var m = ChatMessage(role: .bot, botId: "lead", text: "x")
        m.id = "../../evil/../id"
        let f = archive.file(for: m)
        XCTAssertEqual(f.deletingLastPathComponent().path, archive.directory.path)
        let first = archive.save(m, text: "first", from: "Lead")
        _ = archive.save(m, text: "second", from: "Lead")
        XCTAssertEqual(first, f.path)
        XCTAssertTrue(try String(contentsOf: f, encoding: .utf8).contains("first"))
    }

    func testOldCopiesArePruned() throws {
        let archive = MessageArchive(directory: GroupStore(paths: paths).messages("g"))
        let old = ChatMessage(role: .bot, botId: "lead", text: "old"), fresh = ChatMessage(role: .bot, botId: "lead", text: "fresh")
        archive.save(old, text: "old", from: "Lead"); archive.save(fresh, text: "fresh", from: "Lead")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: archive.file(for: old).path)
        archive.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.file(for: old).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.file(for: fresh).path))
    }

    // Bots read these files but can't write them, so a saved copy can't be forged.

    func testBotsCanReadButNeverWriteTheSavedMessages() throws {
        let bot = try BotStore(paths: paths).create(name: "Ava")
        let dir = GroupStore(paths: paths).messages("g")
        let file = dir.appendingPathComponent("abc.md").path
        try FileManager.default.createDirectory(at: paths.groups.appendingPathComponent("g"), withIntermediateDirectories: true)
        let config = GuardRulesFile.config(for: bot, paths: paths, fullFreedom: true, home: URL(fileURLWithPath: "/nonexistent-home/u"))
        func decide(_ tool: String, _ input: [String: Any]) -> GuardVerdict {
            GuardEngine.decide(tool: tool, input: input, cwd: paths.botDir(bot.id).path, config: config)
        }
        func denied(_ v: GuardVerdict) -> Bool { if case .deny = v { return true } else { return false } }
        XCTAssertTrue(config.protected.contains(dir.path), "listed as protected")
        XCTAssertTrue(denied(decide("Write", ["file_path": file, "content": "forged"])))
        XCTAssertTrue(denied(decide("Edit", ["file_path": file, "old_string": "a", "new_string": "b"])))
        XCTAssertTrue(denied(decide("Bash", ["command": "echo forged > '\(file)'"])))
        XCTAssertTrue(denied(decide("Bash", ["command": "rm '\(file)'"])))
        XCTAssertFalse(denied(decide("Read", ["file_path": file])), "reading is the point")
        XCTAssertFalse(denied(decide("Bash", ["command": "cat '\(file)'"])))
        // The kernel sandbox says the same (as text).
        let profile = BotSandbox(launchpadRoot: paths.root.path, home: "/nonexistent-home/u").profile()
        XCTAssertTrue(profile.contains("/groups/[^/]+/messages(/|$)"))
    }
}
