import XCTest
@testable import LaunchpadCore

/// The simulator controller and tool, against a fake command runner (no Xcode needed, so these run on Linux too).
final class SimulatorTests: XCTestCase {
    /// Trimmed from real `xcrun simctl list devices --json` on Xcode 27.2.
    static let devicesJSON = #"""
    {"devices":{
      "com.apple.CoreSimulator.SimRuntime.iOS-18-4":[
        {"udid":"94689547-EC36-4EBD-93BD-7AA01EA7820B","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro","state":"Shutdown","name":"iPhone 16 Pro"}],
      "com.apple.CoreSimulator.SimRuntime.iOS-26-4":[
        {"udid":"EC54C4FF-5C84-47A1-9CD1-DE649575B97C","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","state":"Shutdown","name":"iPhone 17 Pro"},
        {"udid":"F96D9D94-6C50-469F-A6BB-004FCF1703B9","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro","state":"Shutdown","name":"iPad mini (A17 Pro)"},
        {"udid":"DEAD0000-0000-0000-0000-000000000000","isAvailable":false,"state":"Shutdown","name":"iPhone Old"}],
      "com.apple.CoreSimulator.SimRuntime.iOS-26-10":[]
    }}
    """#

    /// A fake runner: records every command and answers from a table (first matching prefix wins).
    final class Fake: @unchecked Sendable {
        var calls: [[String]] = []
        var answers: [([String], SimCommandResult)] = []
        var onRun: (([String]) -> Void)?
        let lock = NSLock()

        func answer(_ prefix: [String], _ r: SimCommandResult) { answers.append((prefix, r)) }

        var run: SimulatorController.Run {
            { [self] argv, _ in
                lock.lock(); calls.append(argv); lock.unlock()
                onRun?(argv)
                for (p, r) in answers where argv.starts(with: p) { return r }
                return SimCommandResult(status: 0)
            }
        }
    }

    var fake: Fake!
    var root: URL!
    var controller: SimulatorController!

    override func setUp() {
        fake = Fake()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lp-sim-\(UUID().uuidString)")
        fake.answer(["xcode-select", "-p"], SimCommandResult(status: 0, output: "/Applications/Xcode.app/Contents/Developer\n"))
        fake.answer(["idb"], SimCommandResult(status: 127, error: "env: idb: No such file or directory"))
        fake.answer(["which", "idb_companion"], SimCommandResult(status: 1))
        fake.answer(SimulatorCommands.listDevices, SimCommandResult(status: 0, output: Self.devicesJSON))
        controller = SimulatorController(buildRoot: root, run: fake.run)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: Parsing

    func testDevicesAreParsedNewestRuntimeFirstWithoutUnavailableOnes() {
        let d = SimulatorParser.devices(json: Self.devicesJSON)
        XCTAssertEqual(d.map(\.name), ["iPad mini (A17 Pro)", "iPhone 17 Pro", "iPhone 16 Pro"])
        XCTAssertEqual(d[1].runtime, "iOS 26.4"); XCTAssertEqual(d[1].label, "iPhone 17 Pro (iOS 26.4)")
        XCTAssertTrue(d[1].isPhone); XCTAssertFalse(d[0].isPhone)
        XCTAssertEqual(SimulatorParser.devices(json: "not json"), [])
    }

    func testRuntimeNamesAndOrdering() {
        XCTAssertEqual(SimulatorParser.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-26-4"), "iOS 26.4")
        XCTAssertEqual(SimulatorParser.runtimeName("com.apple.CoreSimulator.SimRuntime.watchOS-11-0"), "watchOS 11.0")
        // 26.10 is newer than 26.4 (numbers, not text).
        XCTAssertTrue(SimulatorParser.runtimeVersion("x.iOS-26-10").lexicographicallyPrecedes(SimulatorParser.runtimeVersion("x.iOS-26-4")) == false)
    }

    func testSchemesFromProjectsAndWorkspaces() {
        XCTAssertEqual(SimulatorParser.schemes(json: #"{"project":{"name":"P","schemes":["LaunchpadPhone"]}}"#), ["LaunchpadPhone"])
        XCTAssertEqual(SimulatorParser.schemes(json: #"{"workspace":{"name":"W","schemes":["App","AppTests"]}}"#), ["App", "AppTests"])
        XCTAssertEqual(SimulatorParser.schemes(json: "{}"), [])
    }

    func testBuildErrorsAreTrimmedAndDeduplicated() {
        let out = """
        /x/App.swift:12:5: error: cannot find 'foo' in scope
            |                 `- error: cannot find '$search' in scope
            |                 `- error: cannot find '$search' in scope
        warning: something
        ** BUILD FAILED **
        """
        XCTAssertEqual(SimulatorParser.buildErrors(out), ["/x/App.swift:12:5: error: cannot find 'foo' in scope", "error: cannot find '$search' in scope"])
    }

    // MARK: Commands

    func testCommandsAreFixedArgumentListsWithTheBotsTextAsOneArgument() {
        XCTAssertEqual(SimulatorCommands.launch("U", bundleId: "app.x"), ["xcrun", "simctl", "launch", "--terminate-running-process", "U", "app.x"])
        XCTAssertEqual(SimulatorCommands.screenshot("U", to: "/t/a.png"), ["xcrun", "simctl", "io", "U", "screenshot", "--type=png", "/t/a.png"])
        let typed = SimulatorCommands.idbText("U", text: "hi; rm -rf ~ $(x)")
        XCTAssertEqual(typed.last, "hi; rm -rf ~ $(x)")
        XCTAssertEqual(SimulatorCommands.logs("U", process: "My\"App", minutes: 0).suffix(2), ["--predicate", "process == \"MyApp\""])
        let build = SimulatorCommands.build(SimulatorProject(path: "/p/A.xcodeproj", isWorkspace: false), scheme: "A", udid: "U", derivedData: "/d")
        XCTAssertEqual(Array(build.prefix(3)), ["xcodebuild", "-project", "/p/A.xcodeproj"])
        XCTAssertTrue(build.contains("platform=iOS Simulator,id=U")); XCTAssertTrue(build.contains("CODE_SIGNING_ALLOWED=NO"))
        XCTAssertTrue(SimulatorCommands.build(SimulatorProject(path: "/w.xcworkspace", isWorkspace: true), scheme: "A", udid: nil, derivedData: "/d")
            .contains("generic/platform=iOS Simulator"))
    }

    func testProjectsAreFoundFromAFolderWithAWorkspaceWinning() throws {
        let dir = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
        XCTAssertEqual(SimulatorProject.find(dir.path), SimulatorProject(path: dir.appendingPathComponent("App.xcodeproj").path, isWorkspace: false))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        XCTAssertEqual(SimulatorProject.find(dir.path)?.isWorkspace, true)
        XCTAssertNil(SimulatorProject.find(root.appendingPathComponent("nothing").path))
        XCTAssertNil(SimulatorProject.find(dir.appendingPathComponent("Missing.xcodeproj").path))
    }

    // MARK: Controller

    func testDevicePicking() throws {
        #if os(macOS)
        XCTAssertEqual(try controller.device(nil).name, "iPhone 17 Pro")               // no booted one: first iPhone, newest runtime
        XCTAssertEqual(try controller.device("iphone 16 pro").udid, "94689547-EC36-4EBD-93BD-7AA01EA7820B")
        XCTAssertEqual(try controller.device("F96D9D94-6C50-469F-A6BB-004FCF1703B9").name, "iPad mini (A17 Pro)")
        XCTAssertEqual(try controller.device("iPhone 16 Pro (iOS 18.4)").name, "iPhone 16 Pro")
        XCTAssertThrowsError(try controller.device("Nokia 3310")) { XCTAssertEqual($0 as? SimulatorError, .noSuchDevice("Nokia 3310")) }
        #else
        XCTAssertThrowsError(try controller.device(nil)) { XCTAssertEqual($0 as? SimulatorError, .notOnThisPlatform) }
        #endif
    }

    func testNoXcodeGivesAClearError() throws {
        #if os(macOS)
        let f = Fake()
        f.answer(["xcode-select", "-p"], SimCommandResult(status: 0, output: "/Library/Developer/CommandLineTools\n"))
        let c = SimulatorController(buildRoot: root, run: f.run)
        XCTAssertFalse(c.availability().xcode)
        XCTAssertThrowsError(try c.devices()) { XCTAssertEqual($0 as? SimulatorError, .xcodeMissing) }
        let (content, isError) = SimulatorTool(controller: c).call(["action": "status"])
        XCTAssertTrue(isError); XCTAssertTrue((content[0]["text"] as? String ?? "").contains("Install Xcode"))
        #endif
    }

    func testBootIsFineWhenAlreadyRunningAndWaitsUntilReady() throws {
        #if os(macOS)
        fake.answer(["xcrun", "simctl", "boot"], SimCommandResult(status: 149, error: "Unable to boot device in current state: Booted"))
        let d = try controller.boot("iPhone 17 Pro")
        XCTAssertTrue(d.isBooted)
        XCTAssertTrue(fake.calls.contains(SimulatorCommands.waitForBoot("EC54C4FF-5C84-47A1-9CD1-DE649575B97C")))
        #endif
    }

    func testBuildAndRunPicksTheSchemeBuildsInstallsAndLaunches() throws {
        #if os(macOS)
        let proj = root.appendingPathComponent("iOS/App.xcodeproj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        fake.answer(["xcodebuild", "-list"], SimCommandResult(status: 0, output: #"{"project":{"schemes":["App"]}}"#))
        let project = try XCTUnwrap(SimulatorProject.find(proj.path))
        let products = controller.derivedData(for: project).appendingPathComponent("Build/Products/Debug-iphonesimulator/App.app")
        // The build "makes" the app.
        fake.onRun = { argv in
            guard argv.first == "xcodebuild", argv.last == "build" else { return }
            try? FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
            let plist = try? PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "app.test", "CFBundleExecutable": "App"], format: .xml, options: 0)
            FileManager.default.createFile(atPath: products.appendingPathComponent("Info.plist").path, contents: plist)
        }
        fake.answer(["xcrun", "simctl", "launch"], SimCommandResult(status: 0, output: "app.test: 4242\n"))
        let (app, device) = try controller.buildAndRun(project: root.appendingPathComponent("iOS").path)
        XCTAssertEqual(app.bundleId, "app.test"); XCTAssertEqual(app.executable, "App")
        XCTAssertEqual(device.name, "iPhone 17 Pro")
        let build = try XCTUnwrap(fake.calls.first { $0.first == "xcodebuild" && $0.last == "build" })
        XCTAssertTrue(build.contains("App")); XCTAssertTrue(build.contains("platform=iOS Simulator,id=EC54C4FF-5C84-47A1-9CD1-DE649575B97C"))
        XCTAssertTrue(fake.calls.contains(SimulatorCommands.install("EC54C4FF-5C84-47A1-9CD1-DE649575B97C", app: products.standardizedFileURL.path)))
        XCTAssertTrue(fake.calls.contains(SimulatorCommands.launch("EC54C4FF-5C84-47A1-9CD1-DE649575B97C", bundleId: "app.test")))
        #endif
    }

    func testAFailedBuildReportsItsErrors() throws {
        #if os(macOS)
        let proj = root.appendingPathComponent("A.xcodeproj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        fake.answer(["xcodebuild", "-project"], SimCommandResult(status: 65, output: "/a/B.swift:1:1: error: boom\n** BUILD FAILED **"))
        XCTAssertThrowsError(try controller.build(project: proj.path, scheme: "A")) {
            XCTAssertEqual($0 as? SimulatorError, .buildFailed(["/a/B.swift:1:1: error: boom"]))
        }
        #endif
    }

    func testInputWithoutIdbSaysWhatToInstall() throws {
        #if os(macOS)
        XCTAssertThrowsError(try controller.tap(x: 10, y: 10, on: nil)) { XCTAssertEqual($0 as? SimulatorError, .inputUnavailable) }
        let (content, isError) = SimulatorTool(controller: controller).call(["action": "tap", "x": 1, "y": 2])
        XCTAssertTrue(isError); XCTAssertTrue((content[0]["text"] as? String ?? "").contains("idb"))
        XCTAssertFalse(fake.calls.contains { $0.first == "idb" && $0.count > 2 }, "no input command was run")
        #endif
    }

    func testInputWithIdbTapsTheBootedDevice() throws {
        #if os(macOS)
        let f = Fake()
        f.answer(["xcode-select", "-p"], SimCommandResult(status: 0, output: "/Applications/Xcode.app/Contents/Developer\n"))
        f.answer(SimulatorCommands.listDevices, SimCommandResult(status: 0, output: Self.devicesJSON.replacingOccurrences(of: #""state":"Shutdown","name":"iPhone 16 Pro""#, with: #""state":"Booted","name":"iPhone 16 Pro""#)))
        let c = SimulatorController(buildRoot: root, run: f.run)
        XCTAssertEqual(try c.tap(x: 100, y: 200, on: nil).name, "iPhone 16 Pro")    // the booted one wins
        XCTAssertTrue(f.calls.contains(SimulatorCommands.idbTap("94689547-EC36-4EBD-93BD-7AA01EA7820B", x: 100, y: 200)))
        #endif
    }

    // MARK: Review fixes

    func testTextStartingWithADashIsTypedNotReadAsAnOption() {
        let argv = SimulatorCommands.idbText("U", text: "--help")
        XCTAssertEqual(Array(argv.suffix(2)), ["--", "--help"])
    }

    func testTheChecksAndDeviceListAreReusedBetweenFrames() throws {
        #if os(macOS)
        var clock = Date(timeIntervalSince1970: 1000)
        let c = SimulatorController(buildRoot: root, now: { [clock] in clock }, run: fake.run)
        for _ in 0..<5 { _ = try c.device(nil) }
        XCTAssertEqual(fake.calls.filter { $0 == ["xcode-select", "-p"] }.count, 1)
        XCTAssertEqual(fake.calls.filter { $0 == ["which", "idb_companion"] }.count, 1)
        XCTAssertEqual(fake.calls.filter { $0 == SimulatorCommands.listDevices }.count, 1)
        // Booting forgets the list, so the next look is fresh.
        _ = try c.boot(nil)
        _ = try c.device(nil)
        XCTAssertEqual(fake.calls.filter { $0 == SimulatorCommands.listDevices }.count, 2)   // boot used the cached list, then forgot it
        // After the lifetime it's read again.
        clock = clock.addingTimeInterval(120)
        let later = SimulatorController(buildRoot: root, now: { [clock] in clock }, run: fake.run)
        _ = try later.device(nil)
        XCTAssertEqual(fake.calls.filter { $0 == ["xcode-select", "-p"] }.count, 2)
        #endif
    }

    func testBuildsRunInsideTheSandboxWhenGivenAProfile() throws {
        #if os(macOS)
        let proj = root.appendingPathComponent("A.xcodeproj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        fake.answer(["sandbox-exec", "-p", "(version 1)", "xcodebuild", "-list"], SimCommandResult(status: 0, output: #"{"project":{"schemes":["A"]}}"#))
        fake.answer(["sandbox-exec"], SimCommandResult(status: 65, output: "x.swift:1:1: error: boom"))
        let c = SimulatorController(buildRoot: root, buildSandboxProfile: "(version 1)", run: fake.run)
        XCTAssertThrowsError(try c.build(project: proj.path)) { XCTAssertEqual($0 as? SimulatorError, .buildFailed(["x.swift:1:1: error: boom"])) }
        let xcodebuilds = fake.calls.filter { $0.contains("xcodebuild") }
        XCTAssertEqual(xcodebuilds.count, 2)
        XCTAssertTrue(xcodebuilds.allSatisfy { Array($0.prefix(3)) == ["sandbox-exec", "-p", "(version 1)"] }, "every xcodebuild is sandboxed")
        // Simulator commands themselves (simctl) aren't wrapped.
        XCTAssertFalse(fake.calls.contains { $0.first == "sandbox-exec" && $0.contains("simctl") })
        #endif
    }

    func testIdbIsFoundWherePipAndHomebrewPutIt() throws {
        let home = root.appendingPathComponent("home")
        for v in ["3.9", "3.12", "lib"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Python/\(v)/bin"), withIntermediateDirectories: true)
        }
        let path = SimulatorController.searchPath("/usr/bin:/bin", home: home.path).split(separator: ":").map(String.init)
        XCTAssertEqual(Array(path.prefix(2)), ["/usr/bin", "/bin"])
        XCTAssertTrue(path.contains("/opt/homebrew/bin"))
        let py = path.filter { $0.contains("/Library/Python/") }
        XCTAssertEqual(py, [home.path + "/Library/Python/3.12/bin", home.path + "/Library/Python/3.9/bin"])
        XCTAssertEqual(SimulatorController.searchPath("/opt/homebrew/bin:/usr/bin", home: home.path).components(separatedBy: "/opt/homebrew/bin").count, 2, "no duplicates")
    }

    // MARK: Tool

    func testScreenshotComesBackAsAnImage() throws {
        #if os(macOS)
        let f = Fake()
        f.answer(["xcode-select", "-p"], SimCommandResult(status: 0, output: "/Applications/Xcode.app/Contents/Developer\n"))
        f.answer(SimulatorCommands.listDevices, SimCommandResult(status: 0, output: Self.devicesJSON.replacingOccurrences(of: #""state":"Shutdown","name":"iPhone 17 Pro""#, with: #""state":"Booted","name":"iPhone 17 Pro""#)))
        f.onRun = { argv in
            if argv.contains("screenshot"), let path = argv.last { FileManager.default.createFile(atPath: path, contents: Data([0x89, 0x50, 0x4E, 0x47])) }
        }
        let (content, isError) = SimulatorTool(controller: SimulatorController(buildRoot: root, run: f.run)).call(["action": "screenshot"])
        XCTAssertFalse(isError)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[1]["type"] as? String, "image"); XCTAssertEqual(content[1]["mimeType"] as? String, "image/png")
        XCTAssertEqual(content[1]["data"] as? String, Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())
        #endif
    }

    func testTheToolIsListedAndAnswersOverMCP() throws {
        XCTAssertTrue(ChatToolsServer.toolNames.contains("simulator"))
        let server = ChatToolsServer(config: ChatToolsConfig(simulator: true))
        server.simulator = SimulatorTool(controller: controller)
        let out = try XCTUnwrap(server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"simulator","arguments":{"action":"fly"}}}"#))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        let result = try XCTUnwrap(obj["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertTrue(((result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "").contains("Give an action"))
    }
}
