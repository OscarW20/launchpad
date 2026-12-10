import XCTest
@testable import LaunchpadCore

final class FakeServices: RelayHTTP, RelayCredentials, @unchecked Sendable {
    let lock = NSLock()
    var sent: [URLRequest] = []
    var supabaseStatus = 200
    var supabaseBody = Data()
    var vercelStatus = 201
    var vercelBody = Data("{}".utf8)
    var logins: [String: String] = ["supabase": "sbp_" + String(repeating: "a", count: 40), "vercel": "vcp_" + String(repeating: "b", count: 40)]
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        lock.lock(); sent.append(request); lock.unlock()
        return request.url?.host == "api.supabase.com" ? (supabaseStatus, supabaseBody) : (vercelStatus, vercelBody)
    }
    func token(for service: String) -> String? { logins[service] }
}

final class LeakFlag: @unchecked Sendable { var leaked = false }

final class SecretRelayTests: XCTestCase {
    let owner = BrowserOwner(botId: "backend", scope: "g")
    let secret = "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.SIGNATUREsignatureSIGNATURE123"
    let ref = "abcdefghijklmnopqrst"

    func keys(_ s: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [["name": "anon", "api_key": "eyJ.anon.public0000000"], ["name": "service_role", "api_key": s]])
    }
    func make(allowed: Bool = true, _ f: FakeServices = FakeServices()) -> (SecretRelayService, FakeServices, BrowserBroker, String) {
        let broker = BrowserBroker(), token = broker.issueToken(for: owner)
        f.supabaseBody = keys(secret)
        return (SecretRelayService(http: f, credentials: f, authorize: { broker.owner(forToken: $0.token) }, allowed: { _ in allowed }), f, broker, token)
    }
    func req(_ t: String, key: String = "service_role", name: String = "SUPABASE_SERVICE_ROLE_KEY") -> SecretRelayRequest {
        SecretRelayRequest(token: t, fromProject: ref, key: key, toProject: "my-site", name: name)
    }

    func testShaMatchesTheKnownVectors() {
        XCTAssertEqual(SHA256Digest.hex(of: Array("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256Digest.hex(of: []), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Digest.hex(of: Array(String(repeating: "a", count: 1000).utf8)).count, 64)
    }

    func testTheKeyIsCopiedAndTheBotNeverGetsTheValue() async {
        let (s, f, _, t) = make()
        let r = await s.handle(req(t))
        XCTAssertTrue(r.ok, r.text)
        XCTAssertFalse(r.text.contains(secret), "the value must never come back")
        XCTAssertFalse(r.text.contains("eyJ"), "nor anything shaped like a key")
        XCTAssertTrue(r.text.contains(SecretRelayService.fingerprint(secret)) && r.text.contains("SUPABASE_SERVICE_ROLE_KEY") && r.text.contains("my-site"))
        // What went where: the read uses Supabase's token, the write carries the value to Vercel only.
        XCTAssertEqual(f.sent.count, 2)
        XCTAssertEqual(f.sent[0].url?.host, "api.supabase.com"); XCTAssertEqual(f.sent[1].url?.host, "api.vercel.com")
        let body = String(decoding: f.sent[1].httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains(secret) && body.contains("SUPABASE_SERVICE_ROLE_KEY") && body.contains("\"encrypted\""))
        XCTAssertFalse(String(decoding: f.sent[0].httpBody ?? Data(), as: UTF8.self).contains(secret))
        XCTAssertTrue(f.sent[1].url?.absoluteString.contains("upsert=true") ?? false)
    }

    func testNoFailureCanLeakTheValueOrASignIn() async {
        for status in [400, 422, 500] {
            let f = FakeServices()
            let (s, _, _, t) = make(f)
            // A service that echoes the value (and its own token) back in an error.
            f.vercelStatus = status
            f.vercelBody = Data(("{\"error\":{\"message\":\"bad value " + secret + " with Bearer " + f.logins["vercel"]! + " and " + f.logins["supabase"]! + "\"}}").utf8)
            let r = await s.handle(req(t))
            XCTAssertFalse(r.ok)
            for leak in [secret, f.logins["vercel"]!, f.logins["supabase"]!, "eyJhbGci", "SIGNATURE"] { XCTAssertFalse(r.text.contains(leak), "\(status): \(r.text)") }
        }
        let f2 = FakeServices(); let (s2, _, _, t2) = make(f2)
        f2.supabaseStatus = 401; f2.supabaseBody = Data(secret.utf8)
        let r2 = await s2.handle(req(t2))
        XCTAssertFalse(r2.ok); XCTAssertFalse(r2.text.contains(secret)); XCTAssertEqual(f2.sent.count, 1, "nothing is written when the read failed")
    }

    func testRefusedWithoutFullFreedomWithoutSignInsOrForAnUnknownRun() async {
        let (s, f, _, t) = make(allowed: false)
        let denied = await s.handle(req(t))
        XCTAssertEqual(denied.text, SecretRelayService.needsFullFreedom); XCTAssertTrue(f.sent.isEmpty, "no network call at all")
        let g = FakeServices(); g.logins["vercel"] = nil
        let (s2, _, _, t2) = make(g)
        let noLogin = await s2.handle(req(t2)); XCTAssertFalse(noLogin.ok); XCTAssertTrue(noLogin.text.contains("Vercel")); XCTAssertTrue(g.sent.isEmpty)
        let (s3, f3, _, _) = make()
        let stranger = await s3.handle(req("not-a-token")); XCTAssertFalse(stranger.ok); XCTAssertTrue(f3.sent.isEmpty)
    }

    func testRequestsAreChecked() async {
        let (s, f, _, t) = make()
        func bad(_ r: SecretRelayRequest, _ why: String) async { let x = await s.handle(r); XCTAssertFalse(x.ok, why); XCTAssertTrue(f.sent.isEmpty, why) }
        await bad(req(t, key: "database_password"), "unknown key")
        await bad(req(t, name: "lower-case name"), "bad variable name")
        await bad(req(t, name: "NEXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY"), "a private key into a browser-exposed variable")
        await bad(req(t, key: "secret", name: "VITE_SECRET"), "same for the newer secret key")
        await bad(SecretRelayRequest(token: t, fromProject: "../../x", key: "anon", toProject: "my-site", name: "A"), "project ref shape")
        await bad(SecretRelayRequest(token: t, fromProject: ref, key: "anon", toProject: "a/b", name: "A"), "vercel project shape")
        await bad(SecretRelayRequest(token: t, from: "github", fromProject: ref, key: "anon", toProject: "x", name: "A"), "only supabase for now")
        await bad(SecretRelayRequest(token: t, fromProject: ref, key: "anon", toProject: "x", name: "A", targets: ["staging"]), "target")
        await bad(SecretRelayRequest(token: t, fromProject: ref, key: "anon", toProject: "x", name: "A", teamId: "evil&x=1"), "team id")
        let ok = await s.handle(req(t, key: "anon", name: "NEXT_PUBLIC_SUPABASE_ANON_KEY"))
        XCTAssertTrue(ok.ok, "the public anon key may go to a public variable")
    }

    func testAMaskedOrMissingKeyIsNeverWritten() async {
        let f = FakeServices(); let (s, _, _, t) = make(f)
        f.supabaseBody = keys("sb_secret_••••••••••••")
        let masked = await s.handle(req(t)); XCTAssertFalse(masked.ok); XCTAssertEqual(f.sent.count, 1)
        f.supabaseBody = Data("[]".utf8)
        let none = await s.handle(req(t)); XCTAssertFalse(none.ok)
    }

    func testScrubCutsValuesAndKeyShapes() {
        let text = "x \(secret) y Bearer abcdefghijklmnop1234 z sb_secret_abcdefghijkl vcp_abcdefghijklmnopqrstu"
        let clean = SecretRelayPolicy.scrub(text, values: ["abcdef"])
        for leak in [secret, "abcdefghijklmnop1234", "sb_secret_abcdefghijkl", "vcp_abcdefghijklmnopqrstu"] { XCTAssertFalse(clean.contains(leak), leak) }
    }

    func testTheBridgeRequestHasNoValueAndTheToolOutputNeverShowsOne() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (s, _, broker, t) = make()
        broker.bind(token: t, rootPid: ProcessInfo.processInfo.processIdentifier)
        let flag = LeakFlag()
        let value = secret
        let server = Task.detached {
            for _ in 0..<300 {
                for r in SecretRelayIPC.pending(in: dir) {
                    // Everything on disk while the request waits.
                    for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("requests").path)) ?? [] {
                        let text = (try? String(contentsOfFile: dir.appendingPathComponent("requests/" + f).path, encoding: .utf8)) ?? ""
                        if text.contains(value) { flag.leaked = true }
                    }
                    SecretRelayIPC.respond(to: r, with: await s.handle(r), in: dir)
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        defer { server.cancel() }
        let proj = ref
        let out = await Task.detached {
            SecretRelayTool.call(["from_project": proj, "key": "service_role", "to_project": "my-site", "name": "SUPABASE_SERVICE_ROLE_KEY"], dir: dir, token: t, timeout: 10)
        }.value
        XCTAssertFalse(out.isError, out.text)
        XCTAssertFalse(out.text.contains(secret)); XCTAssertFalse(flag.leaked)
        // And nothing is left behind.
        for sub in ["requests", "responses"] {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(sub).path)) ?? [] { XCTFail("left behind: \(sub)/\(f)") }
        }
    }

    func testTheProcessTreeCheckAppliesToTheRelayToo() async {
        let broker = BrowserBroker(), f = FakeServices(); f.supabaseBody = keys(secret)
        let parents: [Int32: Int32] = [102: 101, 101: 100, 200: 50]
        let s = SecretRelayService(http: f, credentials: f, authorize: SecretRelayService.processTreeAuthorizer(broker: broker, parentOf: { parents[$0] }), allowed: { _ in true })
        let t = broker.issueToken(for: owner); broker.bind(token: t, rootPid: 100)
        var inside = req(t); inside.pid = 102
        var outside = req(t); outside.pid = 200
        let a = await s.handle(inside), b = await s.handle(outside), c = await s.handle(req(t))
        XCTAssertTrue(a.ok); XCTAssertFalse(b.ok); XCTAssertFalse(c.ok)
    }

    func testToolIsListedOnlyForBotsThatDeployAndWhenSwitchedOn() {
        XCTAssertFalse(ChatToolsServer.tools(simulator: false).contains { ($0["name"] as? String) == "move_secret" })
        XCTAssertTrue(ChatToolsServer.tools(simulator: false, relay: true).contains { ($0["name"] as? String) == "move_secret" })
        XCTAssertTrue(ChatToolsRun.wantsRelay(Bot(id: "backend", name: "Backend", role: "Backend engineer (Supabase)")))
        XCTAssertTrue(ChatToolsRun.wantsRelay(Bot(id: "shipper", name: "Shipper", role: "Release engineer (Vercel)")))
        XCTAssertFalse(ChatToolsRun.wantsRelay(Bot(id: "designer", name: "Designer", role: "Product designer")))
        let cfg = ChatToolsConfig(relayDir: "/d", relayToken: "tok")
        XCTAssertTrue(cfg.relay)
        XCTAssertEqual(ChatToolsConfig.from(arguments: cfg.arguments, environment: [:]).relayToken, "tok")
        var o = RunOptions(); o.relayToken = "r"
        XCTAssertEqual(EngineCommand.invocation(for: Bot(id: "b", name: "B"), prompt: "x", botDirectory: URL(fileURLWithPath: "/b"), sessionId: nil, options: o).relayToken, "r")
    }

    func testTheGuardPointsToTheToolInsteadOfJustSayingNo() {
        let cfg = GuardConfig()
        let printKeys = "supabase projects " + "api-" + "keys --project-ref abc"
        for cmd in [printKeys, printKeys + " | vercel env add X production"] {
            guard case .deny(let why) = GuardEngine.decide(tool: "Bash", input: ["command": cmd], cwd: "/tmp", config: cfg) else { return XCTFail("\(cmd) should still be refused") }
            XCTAssertTrue(why.contains("move_secret"), cmd)
        }
        let ghToken = "gh auth " + "token"
        guard case .deny(let other) = GuardEngine.decide(tool: "Bash", input: ["command": ghToken], cwd: "/tmp", config: cfg) else { return XCTFail() }
        XCTAssertFalse(other.contains("move_secret"), "the hint is only for moving keys between services")
    }
}
