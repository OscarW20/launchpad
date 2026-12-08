import XCTest
@testable import LaunchpadCore

/// From Anthropic's "Unhobbling agent harnesses" (8 Dec 2026): plain instructions, no shouting or scripted steps, the real limits
/// told to the bot, and a way to flag a problem nobody is watching for.
final class HarnessAuditTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lp-harness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: The audit: what Launchpad injects stays plain

    private var injected: [String: String] {
        let group = BotGroup(id: "g", name: "g", members: ["lead", "dev"], lead: "lead")
        let bots = ["lead": Bot(id: "lead", name: "Lead"), "dev": Bot(id: "dev", name: "Dev")]
        let prompts = GroupPrompts(group: group, bots: bots, summaryPath: "/s", workspacePath: "/w", handoffPath: "/h")
        var out: [String: String] = [
            "protocol (ask)": LaunchpadProtocol.text(skills: ["x"]),
            "protocol (live)": LaunchpadProtocol.text(skills: [], liveApprovals: true),
            "protocol (free)": LaunchpadProtocol.text(skills: [], liveApprovals: true, fullFreedom: true),
            "chat tools": ChatToolsSetup.instructions,
            "default instructions": Instructions.defaultText(for: Bot(id: "a", name: "A", role: "Helper")),
            "limits": LimitsNote.text(budget: ContextBudget(), limits: RunLimits(), isLead: false, handoffPath: "/h"),
        ]
        for (name, kind) in [("lead start", GroupTurnKind.leadStart), ("lead review", .leadReview), ("member", .member(handedOnBy: "lead")),
                             ("view", .view), ("summary", .summary), ("from you", .fromYou)] {
            out["group \(name)"] = prompts.instruction(for: bots["dev"]!, kind: kind)
        }
        return out
    }

    func testNothingInjectedShoutsOrScriptsOrAsksForWrittenOutReasoning() {
        let shouting = try! NSRegularExpression(pattern: #"\b(IMPORTANT|CRITICAL|MUST|MUST NOT|NEVER|ALWAYS|DO NOT|WARNING|STRICTLY|ABSOLUTELY|REQUIRED)\b"#)
        let scripted = ["step by step", "think out loud", "write out your reasoning", "think carefully", "explain your reasoning", "first, then, finally"]
        for (name, text) in injected {
            XCTAssertNil(shouting.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), "\(name) shouts")
            for phrase in scripted { XCTAssertFalse(text.lowercased().contains(phrase), "\(name) scripts: \(phrase)") }
        }
    }

    func testNoWordIsShoutedInCapitals() {
        // Any word of 4 or more capital letters is a booster (WITHOUT, ONLY, ...), unless it's a file name or an acronym.
        let allowed: Set<String> = ["MEMORY", "SKILL", "CLAUDE", "AGENTS", "HANDOFF", "SUMMARY", "JSON", "HTTP", "HTTPS", "GIFS"]
        let caps = try! NSRegularExpression(pattern: #"\b[A-Z]{4,}\b"#)
        for (name, text) in injected {
            let ns = text as NSString
            for m in caps.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let word = ns.substring(with: m.range)
                XCTAssertTrue(allowed.contains(word), "\(name) shouts \(word)")
            }
        }
    }

    func testGroupInstructionsGiveTheGoalNotAScript() {
        let group = BotGroup(id: "g", name: "g", members: ["lead", "dev"], lead: "lead")
        let p = GroupPrompts(group: group, bots: ["lead": Bot(id: "lead", name: "Lead"), "dev": Bot(id: "dev", name: "Dev")],
                             summaryPath: "/s", workspacePath: "/w", handoffPath: "/h")
        let start = p.instruction(for: Bot(id: "lead", name: "Lead"), kind: .leadStart)
        XCTAssertTrue(start.contains("If you can do it or answer it yourself, do"), "no mandated delegation")
        XCTAssertFalse(start.contains("e.g."), "no scripted example")
        let review = p.instruction(for: Bot(id: "lead", name: "Lead"), kind: .leadReview)
        XCTAssertTrue(review.contains("If the plan or decisions changed"), "files are updated when there's something to say, not as a ritual")
        XCTAssertTrue(p.instruction(for: Bot(id: "dev", name: "Dev"), kind: .member(handedOnBy: "lead")).contains("because the next bot reads it"), "the rule says why")
    }

    func testTheSecurityRulesAreStillThere() {
        let p = LaunchpadProtocol.text(skills: [])
        XCTAssertTrue(p.contains("Never write passwords, API keys or tokens"))
        XCTAssertTrue(LaunchpadProtocol.text(skills: [], liveApprovals: true).contains("approval card"))
        XCTAssertTrue(LaunchpadProtocol.text(skills: [], liveApprovals: true, fullFreedom: true).contains("don't try another way"))
        XCTAssertTrue(LaunchpadProtocol.text(skills: []).contains("[[approve:"))
        XCTAssertTrue(Instructions.defaultText(for: Bot(id: "a", name: "A")).contains("Never put passwords"))
    }

    func testPlanCardsAreOnlyForWhenYouAskForOne() {
        XCTAssertFalse(ChatToolsSetup.instructions.contains("Long tasks"))
        XCTAssertTrue(ChatToolsSetup.instructions.contains("only when the user asks to see your plan"))
        let plan = ChatToolsServer.allTools.first { ($0["name"] as? String) == "share_plan" }
        let text = (plan?["description"] as? String) ?? ""
        XCTAssertFalse(text.contains("Before a long task"))
        XCTAssertTrue(text.contains("asks to see a plan"))
    }

    // MARK: The real limits, in plain words

    func testALimitsNoteSaysWhatTheBotWillActuallyMeet() {
        let budget = ContextBudget(memberMessages: 6, leadMessages: 12, messageChars: 1500, sessionTurns: 12)
        let member = LimitsNote.text(budget: budget, limits: RunLimits(maxHandoffs: 60), isLead: false, handoffPath: "/g/HANDOFF.md")
        XCTAssertTrue(member.contains("6 most recent")); XCTAssertTrue(member.contains("/g/HANDOFF.md"))
        XCTAssertTrue(member.contains("After 12 turns")); XCTAssertTrue(member.contains("60 hand-offs")); XCTAssertTrue(member.contains("3 times"))
        XCTAssertTrue(LimitsNote.text(budget: budget, limits: RunLimits(), isLead: true, handoffPath: nil).contains("12 most recent"))
        // A reset that's switched off isn't mentioned.
        XCTAssertFalse(LimitsNote.text(budget: ContextBudget(sessionTurns: 0), limits: RunLimits(), isLead: false, handoffPath: nil).contains("starts fresh"))
        XCTAssertLessThan(member.count, 700, "it's in every turn's system prompt")
    }

    // MARK: report_problem

    private func server() -> (ChatToolsServer, URL) {
        let file = dir.appendingPathComponent("actions.jsonl")
        return (ChatToolsServer(config: ChatToolsConfig(actionsFile: file.path, botName: "Ava", botId: "ava")), file)
    }

    func testAProblemIsReportedWithoutWaitingForAnAnswer() throws {
        let (s, file) = server()
        let (text, isError) = s.call("report_problem", ["message": "  The credentials file is missing, so I couldn't sign in to Stripe.  "])
        XCTAssertFalse(isError)
        XCTAssertTrue(text.contains("don't wait for an answer"))
        let actions = ChatActionReader(url: file).readNew()
        XCTAssertEqual(actions.count, 1); XCTAssertEqual(actions[0].tool, .reportProblem)
        XCTAssertEqual(actions[0].message, "The credentials file is missing, so I couldn't sign in to Stripe.")
    }

    func testAnEmptyOrHugeReportIsHandled() throws {
        let (s, file) = server()
        XCTAssertTrue(s.call("report_problem", ["message": "   "]).1)
        XCTAssertTrue(s.call("report_problem", [:]).1)
        XCTAssertFalse(s.call("report_problem", ["message": String(repeating: "x", count: 5000)]).1)
        XCTAssertEqual(ChatActionReader(url: file).readNew().first?.message?.count, ChatToolsServer.problemLimit)
        // No actions file: say it in the reply instead.
        let none = ChatToolsServer(config: ChatToolsConfig())
        let r = none.call("report_problem", ["message": "x"])
        XCTAssertTrue(r.1); XCTAssertTrue(r.0.contains("in your reply"))
    }

    func testTheAppGetsTheProblemsToShow() {
        let actions = [ChatAction(tool: .reportProblem, message: "Stripe key rejected"), ChatAction(tool: .reportProblem, message: "   "),
                       ChatAction(tool: .react, emoji: "👍")]
        let result = ChatActionApplier.apply(actions, extras: ChatReplyExtras(), history: [], botId: "ava", planWait: 0)
        XCTAssertEqual(result.problems, ["Stripe key rejected"])
        XCTAssertNil(result.extras.questions, "a problem is a notice, never a question that needs an answer")
        XCTAssertNil(result.extras.plan)
    }

    func testTheToolIsListedForEveryBotAndAddsLittle() throws {
        XCTAssertTrue(ChatToolsServer.toolNames.contains("report_problem"))
        let names = ChatToolsServer.tools(simulator: false).compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("report_problem"))
        let schema = try XCTUnwrap(ChatToolsServer.allTools.first { ($0["name"] as? String) == "report_problem" })
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: schema).count, 700)
    }
}
