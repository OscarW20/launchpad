import XCTest
@testable import LaunchpadCore

struct FakeCatalog: SettingsCatalog {
    var bots: [Bot] = [Bot(id: "growth-lead", name: "Growth Lead", permission: .editWorkspace, connectors: ["notion"], skills: ["caveman"]),
                       Bot(id: "frontend", name: "Frontend", model: "opus")]
    var groups: [BotGroup] = [BotGroup(id: "marketing-ops", name: "Marketing Ops", members: ["frontend"], lead: "growth-lead")]
    var connectors: [(id: String, name: String)] = [("playwright", "Playwright (browser)"), ("notion", "Notion")]
    var skills: [(id: String, name: String)] = [("caveman", "Caveman"), ("dataviz", "Dataviz")]
}

final class FakeApplier: SettingsApplier {
    var state: [String: String] = ["growth-lead|connector|playwright": "off", "growth-lead|permission|": "edit-workspace"]
    var applied: [String] = []
    func key(_ s: ResolvedSetting) -> String { "\(s.request.target ?? "")|\(s.request.kind.rawValue)|\(s.request.key ?? "")" }
    func current(_ s: ResolvedSetting) -> String { state[key(s)] ?? "off" }
    func apply(_ s: ResolvedSetting) throws { state[key(s)] = s.value; applied.append(key(s) + "=" + s.value) }
}

final class SettingsRegistryTests: XCTestCase {
    let cat = FakeCatalog()

    func req(_ kind: SettingRequest.Kind, _ target: String? = nil, _ key: String? = nil, _ value: String) -> SettingRequest {
        SettingRequest(kind: kind, target: target, key: key, value: value)
    }

    func testTheCardReadsAsOneLineForTheChange() throws {
        let r = try SettingsRegistry.resolve(req(.connector, "Growth Lead", "playwright", "on"), in: cat)
        XCTAssertEqual(r.sentence, "turn on **Playwright (browser)** for **Growth Lead**")
        XCTAssertEqual(r.request.target, "growth-lead"); XCTAssertEqual(r.request.key, "playwright"); XCTAssertFalse(r.alreadyThere)
        XCTAssertTrue(try SettingsRegistry.resolve(req(.connector, "growth-lead", "Notion", "on"), in: cat).alreadyThere, "already has it: nothing to tap")
        XCTAssertEqual(try SettingsRegistry.resolve(req(.fullFreedom, "Marketing Ops", nil, "yes"), in: cat).sentence, "turn **Full freedom** on for **Marketing Ops**")
        XCTAssertTrue(try SettingsRegistry.resolve(req(.permission, "frontend", nil, "full-access"), in: cat).sentence.contains("Full access"))
        XCTAssertTrue(try SettingsRegistry.resolve(req(.skill, "frontend", "dataviz", "on"), in: cat).sentence.contains("Dataviz"))
        XCTAssertTrue(try SettingsRegistry.resolve(req(.model, "frontend", nil, "sonnet"), in: cat).sentence.contains("sonnet"))
        XCTAssertTrue(try SettingsRegistry.resolve(req(.appToggle, nil, "shared_tabs", "off"), in: cat).sentence.contains("Shared browser tabs"))
    }

    func testNamesItDoesntKnowAreRefusedWithAPlainReason() {
        func refused(_ r: SettingRequest) -> String? { do { _ = try SettingsRegistry.resolve(r, in: cat); return nil } catch let e as SettingError { return e.message } catch { return "?" } }
        XCTAssertEqual(refused(req(.connector, "Nobody", "playwright", "on")), "I don't know a bot called \"Nobody\".")
        XCTAssertTrue(refused(req(.connector, "frontend", "myspace", "on"))!.contains("There's no app called"))
        XCTAssertTrue(refused(req(.skill, "frontend", "hacking", "on"))!.contains("no skill"))
        XCTAssertTrue(refused(req(.fullFreedom, "Nowhere", nil, "on"))!.contains("group"))
        XCTAssertTrue(refused(req(.appToggle, nil, "disable_the_guard", "on"))!.contains("isn't a setting"))
        XCTAssertNotNil(refused(req(.permission, "frontend", nil, "root")))
        XCTAssertNotNil(refused(req(.connector, "frontend", "playwright", "maybe")))
        XCTAssertNotNil(refused(req(.connector, nil, "playwright", "on")), "a bot is needed")
    }

    func testNoSecretIsEverInvolved() {
        for r in [req(.connector, "frontend", "github_token", "on"), req(.model, "frontend", nil, "sk-ant-api_key"), req(.appToggle, nil, "password", "on"),
                  req(.skill, "frontend", "bearer-secret", "on")] {
            XCTAssertEqual(SettingsRegistry.shapeError(r), .secret, "\(r)")
        }
        XCTAssertTrue(SettingError.secret.message.contains("never set from the chat"))
    }

    func testOnlyATapAppliesAndItIsUndoable() {
        let card = SettingCard(requests: [req(.connector, "growth-lead", "playwright", "on"), req(.permission, "growth-lead", nil, "full-access")])
        let applier = FakeApplier()
        // Asking (and declining) changes nothing.
        let no = SettingsRegistry.decline(card)
        XCTAssertTrue(no.items.allSatisfy { $0.state == .declined }); XCTAssertTrue(applier.applied.isEmpty)
        // The tap applies, remembering what it was.
        let on = SettingsRegistry.enable(card, in: cat, using: applier)
        XCTAssertTrue(on.items.allSatisfy { $0.state == .enabled })
        XCTAssertEqual(applier.state["growth-lead|connector|playwright"], "on"); XCTAssertEqual(on.items[0].before, "off")
        XCTAssertEqual(on.items[1].before, "edit-workspace")
        XCTAssertFalse(on.isPending)
        // Enabling twice does nothing more.
        XCTAssertEqual(SettingsRegistry.enable(on, in: cat, using: applier).items.map(\.state), [.enabled, .enabled]); XCTAssertEqual(applier.applied.count, 2)
        // Undo puts both back.
        let back = SettingsRegistry.undo(on, in: cat, using: applier)
        XCTAssertEqual(back.items.map(\.state), [.undone, .undone])
        XCTAssertEqual(applier.state["growth-lead|connector|playwright"], "off"); XCTAssertEqual(applier.state["growth-lead|permission|"], "edit-workspace")
    }

    func testOneBadItemDoesntStopTheOthers() {
        let card = SettingCard(requests: [req(.connector, "ghost", "playwright", "on"), req(.connector, "growth-lead", "playwright", "on")])
        let applier = FakeApplier()
        let out = SettingsRegistry.enable(card, in: cat, using: applier)
        XCTAssertEqual(out.items.map(\.state), [.failed, .enabled])
        XCTAssertTrue(out.items[0].note!.contains("ghost"))
    }

    func testTheBotHearsWhatHappened() {
        let applier = FakeApplier()
        let card = SettingsRegistry.enable(SettingCard(requests: [req(.connector, "growth-lead", "playwright", "on")]), in: cat, using: applier)
        XCTAssertEqual(SettingsRegistry.answerText(card, in: cat), "Done: Playwright (browser) is on for Growth Lead.")
        XCTAssertTrue(SettingsRegistry.answerText(SettingsRegistry.decline(SettingCard(requests: [req(.fullFreedom, "Marketing Ops", nil, "on")])), in: cat).hasPrefix("No:"))
    }

    // MARK: The tool

    func testTheToolOnlyPostsACardAndNeverChangesAnything() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.jsonl")
        let s = ChatToolsServer(config: ChatToolsConfig(actionsFile: file.path, botName: "Growth Lead", botId: "growth-lead"))
        let (text, isError) = s.call("request_setting", ["changes": [["setting": "connector", "target": "growth-lead", "key": "playwright", "value": "on", "reason": "to open the site"]]])
        XCTAssertFalse(isError, text); XCTAssertTrue(text.contains("Nothing has changed yet"))
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let action = try JSONCoding.decoder().decode(ChatAction.self, from: Data(lines[0].utf8))
        XCTAssertEqual(action.tool, .requestSetting); XCTAssertEqual(action.settings?.first?.kind, .connector)
        // The folder holds nothing but the request: no settings file was written.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["a.jsonl"])
    }

    func testTheToolRefusesUnknownKindsToggleNamesAndSecrets() {
        let s = ChatToolsServer(config: ChatToolsConfig(actionsFile: "/nonexistent/x.jsonl"))
        for bad in [["setting": "guard_rules", "value": "off"], ["setting": "app_toggle", "key": "disable_guard", "value": "on"],
                    ["setting": "connector", "target": "a", "key": "github_token", "value": "on"], ["setting": "permission", "target": "a", "value": "root"],
                    ["setting": "model", "target": "a", "value": "x; rm -rf"]] {
            XCTAssertTrue(s.call("request_setting", ["changes": [bad]]).1, "\(bad)")
        }
        XCTAssertTrue(s.call("request_setting", ["changes": [Any]()]).1)
    }

    func testTheToolIsListedForEveryBotAndTheReaderTurnsItIntoACard() {
        XCTAssertTrue(ChatToolsServer.tools(simulator: false).contains { ($0["name"] as? String) == "request_setting" })
        var extras = ChatReplyExtras()
        XCTAssertTrue(extras.isEmpty)
        extras.settings = SettingCard(requests: [req(.appToggle, nil, "shared_tabs", "on")])
        XCTAssertFalse(extras.isEmpty)
        var m = ChatMessage(role: .bot)
        extras.merge(into: &m)
        XCTAssertEqual(m.settings?.items.count, 1)
        // Old saved messages (no settings field) still decode.
        let old = try? JSONCoding.decoder().decode(ChatMessage.self, from: Data(#"{"id":"a","role":"bot","text":"hi","steps":[],"status":"done","createdAt":"2026-12-01T00:00:00Z"}"#.utf8))
        XCTAssertNil(old?.settings)
    }

    func testComputerUseNeedsTheBotNamed() {
        XCTAssertEqual(SettingsRegistry.shapeError(req(.appToggle, nil, "computer_use", "on")), .missing("which bot (name it as the target: this switch is per bot)"))
        XCTAssertNil(SettingsRegistry.shapeError(req(.appToggle, "frontend", "computer_use", "on")))
        XCTAssertNil(SettingsRegistry.shapeError(req(.appToggle, nil, "shared_tabs", "on")), "the app-wide switches need no bot")
        let s = ChatToolsServer(config: ChatToolsConfig(actionsFile: "/nonexistent/x.jsonl"))
        let (text, isError) = s.call("request_setting", ["changes": [["setting": "app_toggle", "key": "computer_use", "value": "on"]]])
        XCTAssertTrue(isError); XCTAssertTrue(text.contains("which bot"), text)
    }
}
