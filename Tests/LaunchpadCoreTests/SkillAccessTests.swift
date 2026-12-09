import XCTest
@testable import LaunchpadCore

/// Active skills reach every bot in a group, and a bot can open the file the list points to: read only, never write
/// (checked with the real Claude Code 2.1 on 9 Dec 2026: a headless run refused to read the library without these rules).
final class SkillAccessTests: XCTestCase {
    var paths: LaunchpadPaths!
    var bots: BotStore!
    var skillStore: SkillStore!
    var groups: GroupStore!
    var botDir: URL!

    override func setUpWithError() throws {
        paths = LaunchpadPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("lp-skillaccess-\(UUID().uuidString)"))
        try paths.ensureStructure()
        bots = BotStore(paths: paths); skillStore = SkillStore(paths: paths); groups = GroupStore(paths: paths)
        botDir = paths.botDir("ava")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: paths.root) }

    private func addSkill(_ id: String, body: String = "# Style\nUse 8pt spacing.\n") throws {
        let dir = paths.skills.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: \(id)\ndescription: Use for \(id) work\n---\n\(body)".write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    // MARK: Every bot in the group is told

    func testASkillOnForAGroupReachesEveryBotInIt() throws {
        try addSkill("design-system"); try addSkill("brand-voice")
        let store = ActiveSkillsStore(paths: paths)
        let chat = ChatMeta(id: "c1", title: "Team", kind: .group, groupId: "g1")
        try store.set("design-system", on: true, scope: .group("g1"), chat: chat)
        try store.set("brand-voice", on: true, scope: .chat("c1"), chat: chat)
        let library = skillStore.loadAll()
        // The app builds the section from the chat a run belongs to, so every bot that runs in this chat gets the same one.
        for _ in ["lead", "backend", "tester"] {
            let section = ActiveSkillsPrompt.section(ids: store.active(for: chat), library: library, paths: paths)
            XCTAssertEqual(section.skillIds, ["design-system", "brand-voice"], "the group's first, then the chat's")
            XCTAssertTrue(section.text.contains("design-system")); XCTAssertTrue(section.text.contains("brand-voice"))
        }
        // Another group's chat doesn't get them.
        let other = ChatMeta(id: "c2", title: "Other", kind: .group, groupId: "g2")
        XCTAssertEqual(store.active(for: other), [])
    }

    func testTheListsPathOpensTheSameTextAsTheSlashCommandSends() throws {
        try addSkill("design-system", body: "# Style\nSecond line: PINEAPPLE-7421\n")
        let library = skillStore.loadAll()
        let skill = try XCTUnwrap(library.first { $0.id == "design-system" })
        let section = ActiveSkillsPrompt.section(ids: ["design-system"], library: library, paths: paths)
        let path = paths.skills.appendingPathComponent("design-system/SKILL.md").path
        XCTAssertTrue(section.text.contains("(\(path))"))
        // Button route: the bot reads that file. Slash route: the same text is sent inline.
        let fileText = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(fileText.trimmingCharacters(in: .whitespacesAndNewlines), skill.text.trimmingCharacters(in: .whitespacesAndNewlines))
        let slash = SkillCommand.prompt(for: .init(skill: skill, request: "build the page"))
        XCTAssertTrue(slash.contains("PINEAPPLE-7421")); XCTAssertTrue(fileText.contains("PINEAPPLE-7421"))
    }

    // MARK: The file can be read, and only read

    func testTheFoldersABotMayReadAreTheLibraryAndItsOwnLinks() throws {
        let folders = SkillAccess.readFolders(botDir: botDir, paths: paths)
        XCTAssertTrue(folders.contains(paths.skills.path))
        for sub in [".claude/skills", ".agents/skills", ".codex/skills"] { XCTAssertTrue(folders.contains(botDir.appendingPathComponent(sub).path), sub) }
        XCTAssertTrue(folders.contains(BotSandbox.real(paths.skills.path)), "and as the system resolves it")
        XCTAssertEqual(Set(folders).count, folders.count, "no repeats")
        // Nothing that could break a rule or reach wider.
        XCTAssertTrue(folders.allSatisfy { $0.hasPrefix("/") && !$0.contains(",") && !$0.contains("(") && !$0.contains(")") })
        XCTAssertFalse(folders.contains(paths.root.path)); XCTAssertFalse(folders.contains { $0.hasSuffix("/bots") || $0.hasSuffix("/.launchpad") })
    }

    func testFoldersWithBracketsOrCommasAreLeftOutRatherThanBreakTheRule() throws {
        let odd = LaunchpadPaths(root: URL(fileURLWithPath: "/tmp/odd,name (1)/Launchpad"))
        let folders = SkillAccess.readFolders(botDir: odd.botDir("ava"), paths: odd)
        XCTAssertTrue(folders.isEmpty)
    }

    func testRulesAreReadOnlyAndAbsolute() {
        XCTAssertEqual(SkillAccess.readRules(["/Users/me/Launchpad/skills"]), ["Read(//Users/me/Launchpad/skills/**)"])
        XCTAssertEqual(SkillAccess.readRules(["relative/x"]), [])
    }

    private func claudeArgs(_ permission: PermissionLevel, folders: [String], guardOn: Bool = true) -> [String] {
        var o = RunOptions()
        o.readFolders = folders
        if guardOn { o.guardHook = GuardHookSetup(helper: "/h", rulesFile: "/r", askBase: "/a", approvalsDir: "/p") }
        return EngineCommand.claude(prompt: "hi", botDirectory: botDir, model: nil, permission: permission, sessionId: nil, options: o).arguments
    }

    private func allowed(_ args: [String]) -> [String] {
        guard let i = args.firstIndex(of: "--allowedTools") else { return [] }
        return args[i + 1].components(separatedBy: ",")
    }

    func testClaudeIsGivenReadAccessInBothRestrictedModesAndNeverWriteAccess() {
        let folders = SkillAccess.readFolders(botDir: botDir, paths: paths)
        let rules = SkillAccess.readRules(folders)
        XCTAssertFalse(rules.isEmpty)
        for permission in [PermissionLevel.editWorkspace, .readOnly] {
            let args = claudeArgs(permission, folders: folders)
            for r in rules { XCTAssertTrue(allowed(args).contains(r), "\(permission) \(r)") }
            XCTAssertFalse(allowed(args).contains { $0.hasPrefix("Write(") || $0.hasPrefix("Edit(") || $0 == "Write" || $0 == "Edit" }, "never write access")
            XCTAssertFalse(args.contains("--add-dir") && args.drop { $0 != "--add-dir" }.dropFirst().first == paths.skills.path,
                           "not as a working folder (that would let it edit the library)")
        }
        // Read-only mode still refuses writes.
        let ro = claudeArgs(.readOnly, folders: folders)
        XCTAssertTrue(ro.contains("--disallowedTools"))
        // No folders: nothing is added.
        XCTAssertFalse(allowed(claudeArgs(.editWorkspace, folders: [])).contains { $0.hasPrefix("Read(") })
    }

    // MARK: Codex threads hear about skills switched on later

    func testAResumedCodexThreadIsToldTheSkillsAgain() {
        var o = RunOptions()
        o.systemAppend = "Rules and skills"
        o.resumeNote = "The user has these skills switched on: design-system"
        let first = EngineCommand.codex(prompt: "build it", botDirectory: botDir, model: nil, permission: .editWorkspace, threadId: nil, options: o)
        XCTAssertTrue(first.stdin.hasPrefix("<launchpad-rules>\nRules and skills"))
        let resumed = EngineCommand.codex(prompt: "next", botDirectory: botDir, model: nil, permission: .editWorkspace, threadId: "t1", options: o)
        XCTAssertTrue(resumed.stdin.hasPrefix("<launchpad-rules>\nThe user has these skills switched on"))
        XCTAssertTrue(resumed.stdin.hasSuffix("next"))
        o.resumeNote = nil
        XCTAssertEqual(EngineCommand.codex(prompt: "next", botDirectory: botDir, model: nil, permission: .editWorkspace, threadId: "t1", options: o).stdin, "next")
    }
}

/// A skill switched on after a bot's session began still reaches it (a resumed session ignores a new system prompt), and
/// block-style descriptions are read as their text.
final class SkillNoteTests: XCTestCase {
    func testASkillSwitchedOnLaterIsToldOnTheNextResumedTurnOnceOnly() {
        let t = SkillNoteTracker()
        t.began(chat: "c", bot: "ava", ids: [])
        XCTAssertNil(t.noteForResumedTurn(chat: "c", bot: "ava", ids: [], text: ""), "nothing changed")
        XCTAssertEqual(t.noteForResumedTurn(chat: "c", bot: "ava", ids: ["caveman"], text: "SECTION"), "SECTION")
        XCTAssertNil(t.noteForResumedTurn(chat: "c", bot: "ava", ids: ["caveman"], text: "SECTION"), "not repeated every turn")
        XCTAssertEqual(t.noteForResumedTurn(chat: "c", bot: "ava", ids: ["caveman", "x"], text: "BOTH"), "BOTH", "changed again")
        XCTAssertTrue(t.noteForResumedTurn(chat: "c", bot: "ava", ids: [], text: "")?.contains("switched off") ?? false)
        XCTAssertNil(t.noteForResumedTurn(chat: "c", bot: "ava", ids: [], text: ""))
    }

    func testEachBotAndChatIsTrackedOnItsOwn() {
        let t = SkillNoteTracker()
        t.began(chat: "c", bot: "lead", ids: ["a"])
        XCTAssertNil(t.noteForResumedTurn(chat: "c", bot: "lead", ids: ["a"], text: "T"))
        XCTAssertEqual(t.noteForResumedTurn(chat: "c", bot: "dev", ids: ["a"], text: "T"), "T", "a bot that never heard of it is told")
        XCTAssertEqual(t.noteForResumedTurn(chat: "other", bot: "lead", ids: ["a"], text: "T"), "T")
    }

    func testAfterARestartASessionWithSkillsOnIsToldOnce() {
        let t = SkillNoteTracker()
        XCTAssertEqual(t.noteForResumedTurn(chat: "c", bot: "ava", ids: ["caveman"], text: "T"), "T")
        XCTAssertNil(t.noteForResumedTurn(chat: "c", bot: "ava", ids: ["caveman"], text: "T"))
        XCTAssertNil(SkillNoteTracker().noteForResumedTurn(chat: "c", bot: "ava", ids: [], text: ""), "and nothing on says nothing")
    }

    func testAResumedClaudeTurnCarriesTheNoteInTheMessage() {
        var o = RunOptions()
        o.systemAppend = "System text"
        o.resumeNote = "Skills now on: caveman"
        let dir = URL(fileURLWithPath: "/tmp/bot")
        let resumed = EngineCommand.claude(prompt: "build it", botDirectory: dir, model: nil, permission: .editWorkspace, sessionId: "s1", options: o)
        XCTAssertTrue(resumed.stdin.hasPrefix("<launchpad-rules>\nSkills now on: caveman\n</launchpad-rules>"))
        XCTAssertTrue(resumed.stdin.hasSuffix("build it"))
        let fresh = EngineCommand.claude(prompt: "build it", botDirectory: dir, model: nil, permission: .editWorkspace, sessionId: nil, options: o)
        XCTAssertEqual(fresh.stdin, "build it", "a new session has it in the system prompt")
        XCTAssertTrue(fresh.arguments.contains("--append-system-prompt"))
        o.resumeNote = nil
        XCTAssertEqual(EngineCommand.claude(prompt: "x", botDirectory: dir, model: nil, permission: .editWorkspace, sessionId: "s1", options: o).stdin, "x")
    }

    private func front(_ d: String) -> SkillFile.Parsed { SkillFile.parse("---\nname: caveman\n\(d)\n---\n\n# Body\n") }

    func testBlockDescriptionsAreReadAsTheirText() {
        XCTAssertEqual(front("description: >-\n  Terse caveman voice: answer first.\n  Use when the user says /caveman.").description,
                       "Terse caveman voice: answer first. Use when the user says /caveman.")
        XCTAssertEqual(front("description: |\n  Line one\n  Line two").description, "Line one Line two")
        XCTAssertEqual(front("description: >\n  folded text\n\n  more").description, "folded text more")
        XCTAssertEqual(front("description: plain wraps\n  onto the next line").description, "plain wraps onto the next line")
        XCTAssertEqual(front("description: \"quoted one\"").description, "quoted one")
        XCTAssertEqual(front("description: Use for X").description, "Use for X")
        XCTAssertEqual(front("description: >-\n  text").name, "caveman")
        XCTAssertEqual(SkillFile.parse("---\nname: a\ndescription: >-\n  hi there\nlicense: MIT\n---\nbody").body, "body")
        // A key after the block isn't swallowed into it, and a nested key isn't read as a top-level one.
        let p = SkillFile.parse("---\ndescription: >-\n  hi\nname: later\nmetadata:\n  name: nested\n---\nb")
        XCTAssertEqual(p.description, "hi"); XCTAssertEqual(p.name, "later")
    }
}
