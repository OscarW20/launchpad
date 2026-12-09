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
