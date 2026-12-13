import XCTest
@testable import LaunchpadCore

final class FakeSume: RelayHTTP, @unchecked Sendable {
    let lock = NSLock()
    var sent: [URLRequest] = []
    var statusState = "completed"
    var generateStatus = 200
    var generateError = ""
    var models: [[String: Any]]?
    var artifact: [String: Any] = ["type": "image", "url": "https://files.example.com/out.png", "content_type": "image/png"]
    var png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        lock.lock(); sent.append(request); lock.unlock()
        let url = request.url!
        func j(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
        if url.host == "files.example.com" { return (200, png) }
        let path = url.path
        if path.hasSuffix("/models"), let m = models { return (200, j(["data": ["models": m]])) }
        if path.hasSuffix("/image-router/generate") || path.hasSuffix("/video-router/generate") {
            if generateStatus != 200 { return (generateStatus, j(["error": ["message": generateError]])) }
            return (200, j(["data": ["job": ["id": "job_abc12345"]]]))
        }
        if path.hasSuffix("/status") { return (200, j(["data": ["sume_status": statusState, "job": ["id": "job_abc12345"]]])) }
        if path.hasSuffix("/result") {
            return (200, j(["data": ["credits_charged": 12, "result": ["artifacts": [artifact]]]]))
        }
        if path.hasSuffix("/files/upload") { return (200, j(["data": ["public_url": "https://files.example.com/ref.png"]])) }
        return (404, Data("{}".utf8))
    }
}

final class SumeTests: XCTestCase {
    let owner = BrowserOwner(botId: "content-creator", scope: "g")
    let key = "sume_live_Zk39dQ7fLm2pXv8RtYa4WnC6bHj1"
    var tmp: URL!

    override func setUp() {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sume-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: tmp) }

    func make(key k: String? = nil, _ f: FakeSume = FakeSume(), authorized: Bool = true) -> (SumeService, FakeSume, String) {
        let broker = BrowserBroker(), token = broker.issueToken(for: owner)
        let useKey = k ?? key
        let out = tmp.appendingPathComponent("out", isDirectory: true)
        let roots = [tmp.path]
        let s = SumeService(http: f, key: { useKey.isEmpty ? nil : useKey }, authorize: { authorized ? broker.owner(forToken: $0.token) : nil },
                            outputDirectory: { _ in out }, ownRoots: { _ in roots }, sleep: { _ in })
        return (s, f, token)
    }

    func gen(_ t: String, prompt: String = "a poster of two hands", refs: [String] = []) -> SumeRequest {
        SumeRequest(token: t, action: "generate", prompt: prompt, aspect: "2:3", references: refs, name: "poster one")
    }

    func testGenerateSavesThePictureAndReturnsPathAndCostButNeverTheKey() async throws {
        let (s, f, t) = make()
        let r = await s.handle(gen(t))
        XCTAssertTrue(r.ok, r.text)
        XCTAssertFalse(r.text.contains(key))
        XCTAssertTrue(r.text.contains("poster-one.png") && r.text.contains("12 credits"), r.text)
        let file = tmp.appendingPathComponent("out/poster-one.png")
        XCTAssertEqual(try Data(contentsOf: file), f.png)
        // The key went to Sume's API only, and not to the file host.
        for req in f.sent {
            let auth = req.value(forHTTPHeaderField: "Authorization")
            if req.url?.host == "api.sume.com" { XCTAssertEqual(auth, "Bearer \(key)") } else { XCTAssertNil(auth, "the key must not go to \(req.url?.host ?? "")") }
        }
        let body = String(decoding: f.sent.first { $0.url?.path.hasSuffix("/image-router/generate") == true }?.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains("nano-banana-pro") && body.contains("\"2:3\"") && !body.contains(key))
    }

    func testTheKeyIsNeverInTheBridgeFilesOrAnyAnswer() async throws {
        let (s, _, t) = make()
        let dir = tmp.appendingPathComponent("bridge", isDirectory: true)
        let req = gen(t)
        // The tool writes the request: it has the run's token, never the key.
        let tool = Task.detached { SumeTool.call(["action": "generate", "prompt": "x"], dir: dir, token: t, timeout: 5, sleep: { Thread.sleep(forTimeInterval: $0) }) }
        var pending: [SumeRequest] = []
        for _ in 0..<50 where pending.isEmpty { pending = SumeIPC.pending(in: dir); Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertEqual(pending.count, 1)
        let response = await s.handle(pending.isEmpty ? req : pending[0])
        SumeIPC.respond(to: pending[0], with: response, in: dir)
        let out = await tool.value
        XCTAssertFalse(out.isError, out.text)
        XCTAssertFalse(out.text.contains(key))
        let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
        while let f = enumerator?.nextObject() as? URL, !f.hasDirectoryPath {
            XCTAssertFalse(String(decoding: (try? Data(contentsOf: f)) ?? Data(), as: UTF8.self).contains(key), f.path)
        }
    }

    func testAnErrorThatEchoesTheKeyIsScrubbed() async {
        let f = FakeSume(); f.generateStatus = 400; f.generateError = "bad request for Bearer \(key) and key \(key)"
        let (s, _, t) = make(f)
        let r = await s.handle(gen(t))
        XCTAssertFalse(r.ok)
        XCTAssertFalse(r.text.contains(key), r.text)
    }

    func testWithoutTheKeyOrWithoutAnOwnerNothingHappens() async {
        let (s, f, t) = make(key: "")
        let r = await s.handle(gen(t))
        XCTAssertFalse(r.ok); XCTAssertTrue(r.text.contains("Settings › Apps › Sume")); XCTAssertTrue(f.sent.isEmpty)
        let (s2, f2, t2) = make(authorized: false)
        let r2 = await s2.handle(gen(t2))
        XCTAssertFalse(r2.ok); XCTAssertTrue(f2.sent.isEmpty)
    }

    func testAtMostSixPicturesAReply() async {
        let (s, f, t) = make()
        for _ in 0..<SumePolicy.maxStartsPerRun { let r = await s.handle(gen(t)); XCTAssertTrue(r.ok, r.text) }
        let before = f.sent.count
        let r = await s.handle(gen(t))
        XCTAssertFalse(r.ok); XCTAssertEqual(f.sent.count, before, "a seventh picture must not reach Sume")
    }

    func testBadRequestsAreRefusedBeforeAnyCall() async {
        let (s, f, t) = make()
        for bad in [SumeRequest(token: t, action: "generate", prompt: "  "), SumeRequest(token: t, action: "generate", prompt: "x", model: "no pe!"), SumeRequest(token: t, action: "generate", prompt: "x", inputs: "[1]"),
                    SumeRequest(token: t, action: "generate", prompt: "x", inputs: #"{"model":"other"}"#),
                    SumeRequest(token: t, action: "generate", prompt: "x", aspect: "7:3"), SumeRequest(token: t, action: "status", job: "../x"),
                    SumeRequest(token: t, action: "wat")] {
            let r = await s.handle(bad); XCTAssertFalse(r.ok, bad.action)
        }
        XCTAssertTrue(f.sent.isEmpty)
    }

    func testReferencesMustBeTheBotsOwnPicturesAndNotSecrets() async throws {
        let (s, f, t) = make()
        let good = tmp.appendingPathComponent("ref.png"); try f.png.write(to: good)
        let ok = await s.handle(gen(t, refs: [good.path]))
        XCTAssertTrue(ok.ok, ok.text)
        XCTAssertTrue(f.sent.contains { $0.url?.path.hasSuffix("/files/upload") == true })
        let (s2, f2, t2) = make()
        for path in ["/etc/hosts", NSHomeDirectory() + "/.ssh/id_ed25519", tmp.path + "/../outside.png", tmp.appendingPathComponent("notes.txt").path] {
            let r = await s2.handle(gen(t2, refs: [path])); XCTAssertFalse(r.ok, path)
        }
        XCTAssertFalse(f2.sent.contains { $0.url?.path.hasSuffix("/files/upload") == true || $0.url?.path.hasSuffix("generate") == true })
    }

    func testAJobThatIsStillRunningReturnsItsId() async {
        let f = FakeSume(); f.statusState = "processing"
        let (s, _, t) = make(f)
        let r = await s.handle(gen(t), waitSeconds: 6)
        XCTAssertTrue(r.ok); XCTAssertTrue(r.text.contains("job_abc12345"), r.text)
        let st = await s.handle(SumeRequest(token: t, action: "status", job: "job_abc12345"))
        XCTAssertFalse(st.ok); XCTAssertTrue(st.text.hasPrefix("Still working"))
    }

    func testFileNamesCannotEscapeTheFolder() {
        XCTAssertEqual(SumePolicy.safeName("../../etc/passwd", fallback: "x"), "etc-passwd")
        XCTAssertEqual(SumePolicy.safeName("///", fallback: "x"), "x")
    }

    // MARK: Live model list

    func catalog() -> [[String: Any]] {
        [["id": "nano-banana-pro", "name": "Nano Banana Pro", "modality": "image", "pricing": ["credits_per_image": 8]],
         ["id": "seedance-2.5", "name": "Seedance 2.5", "modality": "video", "pricing": ["credits_per_second_by_resolution": ["720p": 1.5, "1080p": 3]]],
         ["id": "flux-pro", "name": "Flux Pro", "modality": "image", "pricing": [:]]]
    }

    func testModelsComeFromSumesLiveListAndCanBeSearched() async {
        let f = FakeSume(); f.models = catalog()
        let (s, _, t) = make(f)
        let r = await s.handle(SumeRequest(token: t, action: "models"))
        XCTAssertTrue(r.ok && r.text.contains("3 models") && r.text.contains("flux-pro [image]") && r.text.contains("seedance-2.5 [video] from 720p 1.5 credits/s"), r.text)
        XCTAssertFalse(r.text.contains(key))
        let q = await s.handle(SumeRequest(token: t, action: "models", query: "seed"))
        XCTAssertTrue(q.text.contains("1 models") && !q.text.contains("flux-pro"), q.text)
        _ = await s.handle(SumeRequest(token: t, action: "models"))
        XCTAssertEqual(f.sent.filter { $0.url?.path.hasSuffix("/models") == true }.count, 1, "the list is cached")
    }

    func testAnyModelInTheLiveListWorksAndAnUnknownOneIsRefusedBeforeSpending() async {
        let f = FakeSume(); f.models = catalog()
        let (s, _, t) = make(f)
        let ok = await s.handle(SumeRequest(token: t, action: "generate", prompt: "a cat", model: "flux-pro", name: "cat"))
        XCTAssertTrue(ok.ok, ok.text)
        let sentModel = String(decoding: f.sent.last { $0.url?.path.hasSuffix("/image-router/generate") == true }?.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(sentModel.contains("flux-pro") && !sentModel.contains("\"resolution\""), "the poster model's own settings are not forced on other models")
        let bad = await s.handle(SumeRequest(token: t, action: "generate", prompt: "a cat", model: "flux"))
        XCTAssertFalse(bad.ok); XCTAssertTrue(bad.text.contains("flux-pro"), bad.text)
        XCTAssertFalse(f.sent.contains { $0.url?.path.hasSuffix("generate") == true && String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("\"flux\"") })
    }

    func testWhenTheListCantBeFetchedAnyWellFormedIdIsPassedOn() async {
        let (s, f, t) = make()   // no /models route: 404
        let r = await s.handle(SumeRequest(token: t, action: "generate", prompt: "x", model: "some-new-model"))
        XCTAssertTrue(r.ok, r.text)
        XCTAssertTrue(String(decoding: f.sent.last { $0.url?.path.hasSuffix("/image-router/generate") == true }?.httpBody ?? Data(), as: UTF8.self).contains("some-new-model"))
        let m = await s.handle(SumeRequest(token: t, action: "models"))
        XCTAssertTrue(m.ok && m.text.contains("nano-banana-pro") && m.text.contains("passed on"), m.text)
    }

    func testInputsAreSentAsTheyAre() async {
        let f = FakeSume(); f.models = catalog()
        let (s, _, t) = make(f)
        _ = await s.handle(SumeRequest(token: t, action: "generate", prompt: "x", model: "nano-banana-pro", inputs: #"{"resolution":"4K","seed":7}"#))
        let body = (try? JSONSerialization.jsonObject(with: f.sent.last { $0.url?.path.hasSuffix("/image-router/generate") == true }?.httpBody ?? Data())) as? [String: Any]
        XCTAssertEqual(body?["resolution"] as? String, "4K"); XCTAssertEqual(body?["seed"] as? Int, 7)
        XCTAssertEqual(body?["model"] as? String, "nano-banana-pro"); XCTAssertEqual(body?["mode"] as? String, "async")
        let dir = tmp.appendingPathComponent("b")
        let tool = Task.detached { SumeTool.call(["action": "generate", "prompt": "x", "inputs": ["seed": 7]], dir: dir, token: t, timeout: 3, sleep: { Thread.sleep(forTimeInterval: $0) }) }
        var pending: [SumeRequest] = []
        for _ in 0..<30 where pending.isEmpty { pending = SumeIPC.pending(in: dir); try? await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(pending.first?.inputs.map { $0.contains("\"seed\"") }, true)
        if let first = pending.first { SumeIPC.respond(to: first, with: .init(ok: true, text: "ok"), in: dir) }
        _ = await tool.value
    }

    func testVideoModelsUseTheVideoRouterAndSaveAnMp4() async throws {
        let f = FakeSume(); f.models = catalog()
        f.artifact = ["type": "video", "url": "https://files.example.com/clip.mp4", "content_type": "video/mp4"]
        let (s, _, t) = make(f)
        let img = tmp.appendingPathComponent("ref.png"); try f.png.write(to: img)
        let r = await s.handle(SumeRequest(token: t, action: "generate", prompt: "a wave", model: "seedance-2.5", references: [img.path], name: "wave", inputs: #"{"duration":5}"#))
        XCTAssertTrue(r.ok && r.text.contains("wave.mp4"), r.text)
        let req = f.sent.first { $0.url?.path.hasSuffix("/video-router/generate") == true }
        XCTAssertNotNil(req)
        let body = (try? JSONSerialization.jsonObject(with: req?.httpBody ?? Data())) as? [String: Any]
        XCTAssertEqual(body?["duration"] as? Int, 5); XCTAssertNotNil(body?["reference_image_urls"]); XCTAssertNil(body?["num_images"])
        XCTAssertFalse(f.sent.contains { $0.url?.path.hasSuffix("/image-router/generate") == true })
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("out/wave.mp4").path))
    }

    // MARK: Wiring

    func testTheToolIsOnlyListedWhenSumeIsOn() {
        XCTAssertFalse(ChatToolsServer.tools(simulator: false).contains { ($0["name"] as? String) == "sume" })
        XCTAssertTrue(ChatToolsServer.tools(simulator: false, sume: true).contains { ($0["name"] as? String) == "sume" })
        let cfg = ChatToolsConfig(sumeDir: "/d", sumeToken: "tok")
        let back = ChatToolsConfig.from(arguments: cfg.arguments, environment: [:])
        XCTAssertEqual(back.sumeDir, "/d"); XCTAssertEqual(back.sumeToken, "tok"); XCTAssertTrue(back.sume)
        XCTAssertFalse(ChatToolsConfig().sume)
        XCTAssertFalse(cfg.arguments.joined(separator: " ").contains(key))
        var o = RunOptions(); o.sumeToken = "s"
        XCTAssertEqual(EngineCommand.invocation(for: Bot(id: "b", name: "B"), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil, options: o).sumeToken, "s")
    }

    func testTheCatalogEntryIsANativeAppAndItsKeyNeverReachesTheEngine() throws {
        let preset = try XCTUnwrap(ConnectorCatalog.preset("sume"))
        XCTAssertTrue(preset.native)
        let c = try preset.connector(settings: [:])
        XCTAssertTrue(c.native)
        let back = try JSONDecoder().decode(Connector.self, from: JSONEncoder().encode(c))
        XCTAssertTrue(back.native)
        let secrets = MemorySecretStore()
        try secrets.setSecret(key, for: c.envAccount("SUME_API_KEY"))
        XCTAssertEqual(c.envAccount("SUME_API_KEY"), "connector.sume.env.SUME_API_KEY")
        for engine in [BotEngine.claude, .codex] {
            let env = MCPConfig.environment([c], secrets: secrets, engine: engine)
            XCTAssertFalse(env.values.contains(key)); XCTAssertTrue(env.isEmpty)
        }
        XCTAssertTrue(MCPConfig.serversOnly([c]).isEmpty)
        // An older connector file has no "native": it decodes as a normal server.
        let old = try JSONDecoder().decode(Connector.self, from: Data(#"{"id":"x","name":"X","kind":"stdio","command":"npx"}"#.utf8))
        XCTAssertFalse(old.native)
        XCTAssertEqual(MCPConfig.serversOnly([old]).count, 1)
    }

    func testTheGuardPointsToTheSumeTool() {
        let cfg = GuardConfig()
        let cmd = "printenv " + "SUME_API_KEY"
        guard case .deny(let why) = GuardEngine.decide(tool: "Bash", input: ["command": cmd], cwd: "/tmp", config: cfg) else { return XCTFail("should be refused") }
        XCTAssertTrue(why.contains("sume tool") && why.contains("Settings › Apps › Sume"), why)
        guard case .deny(let other) = GuardEngine.decide(tool: "Bash", input: ["command": "printenv " + "FOO_TOKEN"], cwd: "/tmp", config: cfg) else { return XCTFail() }
        XCTAssertFalse(other.contains("sume tool"))
    }
}
