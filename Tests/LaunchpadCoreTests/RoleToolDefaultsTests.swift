import XCTest
@testable import LaunchpadCore

final class RoleToolDefaultsTests: XCTestCase {
    var paths: LaunchpadPaths!
    var store: BotStore!
    let all = ["github", "vercel", "playwright", "supabase"]

    override func setUpWithError() throws {
        paths = LaunchpadPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("lp-roletools-\(UUID().uuidString)"))
        try paths.ensureStructure()
        store = BotStore(paths: paths)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: paths.root) }

    @discardableResult
    private func make(_ id: String, connectors: [String]? = nil) throws -> Bot {
        var bot = Bot(id: id, name: id, connectors: connectors ?? all)
        bot.role = "whatever"
        try FileManager.default.createDirectory(at: paths.botDir(id), withIntermediateDirectories: true)
        try store.save(bot)
        return bot
    }

    private func connectors(_ id: String) throws -> [String] { try store.load(id: id).connectors }

    // MARK: Roles

    func testNumberedCopiesBelongToTheirRole() {
        XCTAssertEqual(RoleToolDefaults.role(ofBotId: "backend"), "backend")
        XCTAssertEqual(RoleToolDefaults.role(ofBotId: "backend-2"), "backend")
        XCTAssertEqual(RoleToolDefaults.role(ofBotId: "backend-2-2"), "backend")
        XCTAssertEqual(RoleToolDefaults.role(ofBotId: "chief-of-staff"), "chief-of-staff")
        XCTAssertEqual(RoleToolDefaults.role(ofBotId: "chief-of-staff-3"), "chief-of-staff")
        XCTAssertNil(RoleToolDefaults.role(ofBotId: "researcher"))
        XCTAssertNil(RoleToolDefaults.role(ofBotId: "backend-helper"), "a custom bot is not a copy")
        XCTAssertNil(RoleToolDefaults.role(ofBotId: "my-backend"))
    }

    func testTheTableIsWhatWasAskedFor() {
        let t = RoleToolDefaults.table
        XCTAssertEqual(t["lead"], ["github"]); XCTAssertEqual(t["backend"], ["github", "supabase"])
        XCTAssertEqual(t["frontend"], ["github", "vercel", "playwright"]); XCTAssertEqual(t["tester"], ["github", "playwright"])
        XCTAssertEqual(t["designer"], ["playwright"]); XCTAssertEqual(t["shipper"], ["github", "vercel"]); XCTAssertEqual(t["reviewer"], ["github"])
        XCTAssertEqual(t["planner"], []); XCTAssertEqual(t["chief-of-staff"], [])
        for (_, keep) in t { XCTAssertTrue(keep.isSubset(of: RoleToolDefaults.managed)) }
    }

    // MARK: The plan

    func testOnlyTheFourHeavyAppsAreEverTakenOffAndNothingIsAdded() {
        let bots = [
            Bot(id: "planner", name: "P", connectors: all + ["atlassian", "linear"]),
            Bot(id: "backend", name: "B", connectors: ["supabase"]),                  // already lean: nothing to do, nothing added
            Bot(id: "researcher", name: "R", connectors: all),                        // custom: untouched
            Bot(id: "lead-2", name: "L", connectors: ["github", "notion", "vercel"]),
        ]
        let plan = RoleToolDefaults.plan(for: bots)
        XCTAssertEqual(plan, [.init(botId: "lead-2", removed: ["vercel"]), .init(botId: "planner", removed: all)])
    }

    // MARK: Applying and undoing

    func testApplyingKeepsEachRolesAppsAndRecordsWhatWasRemoved() throws {
        try make("backend"); try make("tester-2"); try make("chief-of-staff"); try make("planner-3", connectors: all + ["atlassian"])
        try make("researcher")
        let d = RoleToolDefaultsStore(paths: paths)
        XCTAssertFalse(d.hasRun)
        let changes = try d.applyOnce()
        XCTAssertEqual(changes.map(\.botId), ["backend", "chief-of-staff", "planner-3", "tester-2"])
        XCTAssertEqual(try connectors("backend"), ["github", "supabase"])
        XCTAssertEqual(try connectors("tester-2"), ["github", "playwright"])
        XCTAssertEqual(try connectors("chief-of-staff"), [])
        XCTAssertEqual(try connectors("planner-3"), ["atlassian"], "other apps stay")
        XCTAssertEqual(try connectors("researcher"), all, "a custom bot keeps everything")
        let r = try XCTUnwrap(d.record())
        XCTAssertEqual(r.botCount, 4); XCTAssertFalse(r.isUndone)
        XCTAssertEqual(r.changes.first { $0.botId == "backend" }?.removed, ["vercel", "playwright"])
    }

    func testItOnlyRunsOnce() throws {
        try make("backend")
        let d = RoleToolDefaultsStore(paths: paths)
        XCTAssertEqual(try d.applyOnce().count, 1)
        // You turn Vercel back on for Backend: a second start doesn't take it off again.
        var b = try store.load(id: "backend"); b.connectors.append("vercel"); try store.save(b)
        XCTAssertEqual(try d.applyOnce(), [])
        XCTAssertTrue(try connectors("backend").contains("vercel"))
    }

    func testNothingToChangeRecordsNothing() throws {
        try make("backend", connectors: ["github", "supabase"])
        let d = RoleToolDefaultsStore(paths: paths)
        XCTAssertEqual(try d.applyOnce(), [])
        XCTAssertFalse(d.hasRun, "so a bot added later can still be tidied once")
    }

    func testUndoPutsEverythingBackAndSticks() throws {
        try make("backend"); try make("frontend-2"); try make("planner")
        let d = RoleToolDefaultsStore(paths: paths)
        try d.applyOnce()
        XCTAssertEqual(try d.undo(), 3)
        for id in ["backend", "frontend-2", "planner"] { XCTAssertEqual(Set(try connectors(id)), Set(all), id) }
        XCTAssertTrue(try XCTUnwrap(d.record()).isUndone)
        // It isn't redone behind your back, and a second undo does nothing.
        XCTAssertEqual(try d.applyOnce(), [])
        XCTAssertEqual(try d.undo(), 0)
        // But you can apply it again on purpose.
        XCTAssertEqual(try d.apply().count, 3)
        XCTAssertEqual(try connectors("backend"), ["github", "supabase"])
    }

    func testUndoSkipsWhatYouAlreadyTurnedBackOnAndBotsThatAreGone() throws {
        try make("backend"); try make("shipper")
        let d = RoleToolDefaultsStore(paths: paths)
        try d.applyOnce()
        var b = try store.load(id: "backend"); b.connectors.append("vercel"); try store.save(b)      // turned on by hand
        try FileManager.default.removeItem(at: paths.botDir("shipper"))                                // deleted
        XCTAssertEqual(try d.undo(), 1, "only backend still lacked something (playwright)")
        XCTAssertEqual(Set(try connectors("backend")), Set(all))
        XCTAssertEqual(try connectors("backend").filter { $0 == "vercel" }.count, 1, "no duplicates")
    }

    func testTheRecordIsInTheDataFolder() throws {
        try make("planner")
        let d = RoleToolDefaultsStore(paths: paths)
        try d.applyOnce()
        XCTAssertEqual(d.file.deletingLastPathComponent().lastPathComponent, paths.launchpadData.lastPathComponent)
    }

    func testWeightNotesForTheSettingsList() {
        for id in all { XCTAssertNotNil(RoleToolDefaults.weightNote(for: id), id) }
        XCTAssertNil(RoleToolDefaults.weightNote(for: "linear"))
    }
}
