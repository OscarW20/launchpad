import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Moves a secret from one service to another for a bot, without the bot ever having it.
///
/// The bot names a source (a Supabase project's key) and a destination (a Vercel project's environment variable). The app, which
/// holds the sign-ins, fetches the key and writes it itself. What goes back to the bot is "done", the names and a short fingerprint of
/// the value: never the value, and nothing the services said that could contain it (errors are cut down to a status and a plain reason,
/// and anything that looks like a key is scrubbed). The request carries no value either, so there is nothing to find in the bridge
/// files, the transcript or a log.
public struct SecretRelayRequest: Codable, Equatable, Sendable {
    public var id: String
    public var token: String
    public var pid: Int32?
    public var from: String
    public var fromProject: String
    public var key: String
    public var to: String
    public var toProject: String
    public var name: String
    public var targets: [String]?
    public var teamId: String?

    public init(id: String = UUID().uuidString, token: String, pid: Int32? = nil, from: String = "supabase", fromProject: String,
                key: String, to: String = "vercel", toProject: String, name: String, targets: [String]? = nil, teamId: String? = nil) {
        self.id = id; self.token = token; self.pid = pid; self.from = from; self.fromProject = fromProject; self.key = key
        self.to = to; self.toProject = toProject; self.name = name; self.targets = targets; self.teamId = teamId
    }
}

public struct SecretRelayResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var text: String
    public init(ok: Bool, text: String) { self.ok = ok; self.text = text }
}

public protocol RelayHTTP: Sendable {
    /// Status code and body.
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data)
}

public protocol RelayCredentials: Sendable {
    /// The user's sign-in for a service ("supabase", "vercel"), or nil if there isn't one. Never leaves the app.
    func token(for service: String) -> String?
}

public enum SecretRelayPolicy {
    /// Keys that can be read from Supabase: the two legacy keys, and the newer secret and publishable keys.
    public static let supabaseKeys = ["service_role", "anon", "secret", "publishable"]
    /// Keys that must never be handed to a browser-exposed variable.
    public static let privateKeys: Set<String> = ["service_role", "secret"]
    static let browserExposedPrefixes = ["NEXT_PUBLIC_", "PUBLIC_", "VITE_", "EXPO_PUBLIC_", "REACT_APP_", "GATSBY_", "NUXT_PUBLIC_", "NEXT_PUBLIC", "STORYBOOK_"]
    public static let vercelTargets = ["production", "preview", "development"]

    public static func validate(_ r: SecretRelayRequest) -> String? {
        guard r.from == "supabase", r.to == "vercel" else { return "Only Supabase → Vercel is supported so far." }
        guard supabaseKeys.contains(r.key) else { return "Key must be one of: \(supabaseKeys.joined(separator: ", "))." }
        guard r.fromProject.range(of: #"^[a-z0-9]{20}$"#, options: .regularExpression) != nil else {
            return "from_project is the Supabase project ref (20 lowercase letters and digits, the subdomain of its URL)."
        }
        guard r.toProject.range(of: #"^[A-Za-z0-9._-]{1,100}$"#, options: .regularExpression) != nil else { return "to_project is the Vercel project name or id." }
        guard r.name.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) != nil else {
            return "name must be an environment variable name like SUPABASE_SERVICE_ROLE_KEY."
        }
        if privateKeys.contains(r.key), browserExposedPrefixes.contains(where: { r.name.uppercased().hasPrefix($0) }) {
            return "That variable name is exposed to browsers, so a \(r.key) key can't go there. Use a server-only name."
        }
        if let t = r.targets, (t.isEmpty || !t.allSatisfy(vercelTargets.contains)) { return "targets must be some of: \(vercelTargets.joined(separator: ", "))." }
        if let team = r.teamId, team.range(of: #"^team_[A-Za-z0-9]{10,40}$"#, options: .regularExpression) == nil { return "team_id looks like team_abc123…" }
        return nil
    }

    /// Cuts anything that is, or looks like, a secret out of text that might go back to a bot or a log.
    public static func scrub(_ text: String, values: [String]) -> String {
        var out = text
        for v in values where v.count >= 6 { out = out.replacingOccurrences(of: v, with: "[hidden]") }
        let patterns = [#"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, #"\bsb_(secret|publishable)_[A-Za-z0-9_-]{8,}"#,
                        #"\b(sbp|vcp|vercel)_[A-Za-z0-9_-]{16,}"#, #"\bBearer\s+[A-Za-z0-9._~+/=-]{12,}"#,
                        // Other common key shapes: Anthropic/OpenAI (sk-…), GitHub, Slack, AWS, Sume.
                        #"\bsk-[A-Za-z0-9_-]{20,}"#, #"\bgh[pousr]_[A-Za-z0-9]{20,}"#, #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#, #"\bAKIA[0-9A-Z]{16}\b"#, #"\bsume_[A-Za-z0-9_]{16,}"#]
        for p in patterns { out = out.replacingOccurrences(of: p, with: "[hidden]", options: .regularExpression) }
        return out
    }
}

public final class SecretRelayService: @unchecked Sendable {
    private let http: RelayHTTP
    private let credentials: RelayCredentials
    private let authorize: @Sendable (SecretRelayRequest) -> BrowserOwner?
    private let allowed: @Sendable (SecretRelayRequest) -> Bool

    /// `authorize`: who is asking (nil = refused); `allowed`: whether this run may move secrets without a card (Full freedom).
    public init(http: RelayHTTP, credentials: RelayCredentials, authorize: @escaping @Sendable (SecretRelayRequest) -> BrowserOwner?,
                allowed: @escaping @Sendable (SecretRelayRequest) -> Bool) {
        self.http = http; self.credentials = credentials; self.authorize = authorize; self.allowed = allowed
    }

    public static func processTreeAuthorizer(broker: BrowserBroker, parentOf: @escaping @Sendable (Int32) -> Int32?) -> @Sendable (SecretRelayRequest) -> BrowserOwner? {
        { r in broker.owner(forToken: r.token, peerPid: r.pid, parentOf: parentOf) }
    }

    public static let needsFullFreedom = "Moving a secret between services needs Full freedom in this group, so there is no card to approve it. Ask the user to switch it on, or to do this step themselves."

    public func handle(_ r: SecretRelayRequest) async -> SecretRelayResponse {
        guard authorize(r) != nil else { return .init(ok: false, text: "The secret relay isn't available to this run.") }
        if let problem = SecretRelayPolicy.validate(r) { return .init(ok: false, text: problem) }
        guard allowed(r) else { return .init(ok: false, text: Self.needsFullFreedom) }
        guard let supabase = credentials.token(for: "supabase"), !supabase.isEmpty else {
            return .init(ok: false, text: "Launchpad isn't signed in to Supabase. Ask the user to add the Supabase connector's access token in Apps.")
        }
        guard let vercel = credentials.token(for: "vercel"), !vercel.isEmpty else {
            return .init(ok: false, text: "Launchpad isn't signed in to Vercel. Ask the user to sign in to Vercel (the Vercel connector, or `vercel login`).")
        }
        var known = [supabase, vercel]

        // 1. Read the key.
        var value: String
        do {
            var req = URLRequest(url: URL(string: "https://api.supabase.com/v1/projects/\(r.fromProject)/api-keys?reveal=true")!)
            req.setValue("Bearer \(supabase)", forHTTPHeaderField: "Authorization")
            req.timeoutInterval = 30
            let (status, body) = try await http.send(req)
            guard (200..<300).contains(status) else {
                return .init(ok: false, text: Self.sourceProblem(status: status))
            }
            guard let found = Self.pickKey(r.key, from: body) else {
                return .init(ok: false, text: "Supabase has no \(r.key) key for that project.")
            }
            value = found
            known.append(found)
        } catch { return .init(ok: false, text: "Couldn't reach Supabase.") }

        // 2. Write it.
        let fingerprint = Self.fingerprint(value)
        do {
            var comps = URLComponents(string: "https://api.vercel.com/v10/projects/\(r.toProject)/env")!
            comps.queryItems = [URLQueryItem(name: "upsert", value: "true")] + (r.teamId.map { [URLQueryItem(name: "teamId", value: $0)] } ?? [])
            var req = URLRequest(url: comps.url!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(vercel)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 30
            let targets = r.targets ?? SecretRelayPolicy.vercelTargets
            req.httpBody = try JSONSerialization.data(withJSONObject: ["key": r.name, "value": value, "type": "encrypted", "target": targets] as [String: Any])
            value = ""
            let (status, body) = try await http.send(req)
            guard (200..<300).contains(status) else {
                return .init(ok: false, text: Self.destinationProblem(status: status, body: body, known: known))
            }
            return .init(ok: true, text: "Done: copied the Supabase \(r.fromProject) \(r.key) key into Vercel project \(r.toProject) as \(r.name) (\(targets.joined(separator: ", "))). Fingerprint \(fingerprint) (first 8 hex digits of its SHA-256). The value was not shown to you.")
        } catch { return .init(ok: false, text: "Couldn't reach Vercel.") }
    }

    static func sourceProblem(status: Int) -> String {
        switch status {
        case 401, 403: return "Supabase refused the sign-in (\(status)): the access token is missing a permission or has expired."
        case 404: return "Supabase has no project with that ref (404), or this account can't see it."
        default: return "Supabase answered \(status)."
        }
    }

    static func destinationProblem(status: Int, body: Data, known: [String]) -> String {
        switch status {
        case 401, 403: return "Vercel refused the sign-in (\(status)): the token is missing a permission or has expired, or the project is in a team (pass team_id)."
        case 404: return "Vercel has no project with that name or id (404). If it belongs to a team, pass team_id."
        case 409: return "Vercel says that variable already exists in a way it can't replace (409)."
        default:
            // Vercel's error text is short and plain; it is still scrubbed, and cut, in case it echoes anything.
            let message = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]).flatMap { ($0["error"] as? [String: Any])?["message"] as? String } ?? ""
            let clean = SecretRelayPolicy.scrub(message, values: known).prefix(160)
            return "Vercel answered \(status)" + (clean.isEmpty ? "." : ": \(clean)")
        }
    }

    /// Finds the key in Supabase's `api-keys` answer: legacy keys by name, newer ones by type.
    static func pickKey(_ kind: String, from body: Data) -> String? {
        guard let list = (try? JSONSerialization.jsonObject(with: body)) as? [[String: Any]] else { return nil }
        let match = list.first { item in
            if kind == "service_role" || kind == "anon" { return item["name"] as? String == kind }
            return item["type"] as? String == kind
        }
        guard let key = match?["api_key"] as? String, !key.isEmpty, !key.contains("•"), !key.contains("*") else { return nil }
        return key
    }

    public static func fingerprint(_ value: String) -> String { SHA256Digest.hex(of: Array(value.utf8)).prefix(8).description }
}

/// SHA-256 (Core can't use CryptoKit on Linux). For the fingerprint only.
public enum SHA256Digest {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
        0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

    public static func hex(of message: [UInt8]) -> String {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var m = message
        m.append(0x80)
        while m.count % 64 != 56 { m.append(0) }
        let bits = UInt64(message.count) * 8
        for i in (0..<8).reversed() { m.append(UInt8((bits >> (UInt64(i) * 8)) & 0xff)) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: m.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 { let j = chunk + i * 4; w[i] = UInt32(m[j]) << 24 | UInt32(m[j + 1]) << 16 | UInt32(m[j + 2]) << 8 | UInt32(m[j + 3]) }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25), ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22), maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}

/// The folder the `move_secret` tool (in the bot's process) and the app talk through: one request file, one answer file. Requests carry no secret.
public enum SecretRelayIPC {
    static func dir(_ d: URL, _ sub: String) -> URL { d.appendingPathComponent(sub, isDirectory: true) }

    public static func submit(_ request: SecretRelayRequest, in dir: URL, timeout: TimeInterval = 90, fileManager fm: FileManager = .default,
                              sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }, now: () -> Date = Date.init) -> SecretRelayResponse {
        try? fm.createDirectory(at: Self.dir(dir, "requests"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.dir(dir, "responses"), withIntermediateDirectories: true)
        let name = request.id + ".json"
        let reqURL = Self.dir(dir, "requests").appendingPathComponent(name), resURL = Self.dir(dir, "responses").appendingPathComponent(name)
        guard let data = try? JSONCoding.lineEncoder().encode(request), (try? data.write(to: reqURL, options: .atomic)) != nil else {
            return .init(ok: false, text: "Couldn't reach the app.")
        }
        let deadline = now().addingTimeInterval(timeout)
        while now() < deadline {
            if let d = fm.contents(atPath: resURL.path), let res = try? JSONCoding.decoder().decode(SecretRelayResponse.self, from: d) {
                try? fm.removeItem(at: resURL); try? fm.removeItem(at: reqURL)
                return res
            }
            sleep(0.2)
        }
        try? fm.removeItem(at: reqURL)
        return .init(ok: false, text: "The app didn't answer in time.")
    }

    public static func pending(in dir: URL, staleAfter: TimeInterval = 300, fileManager fm: FileManager = .default, now: Date = Date()) -> [SecretRelayRequest] {
        guard let names = try? fm.contentsOfDirectory(atPath: Self.dir(dir, "requests").path) else { return [] }
        var out: [(Date, SecretRelayRequest)] = []
        for n in names where n.hasSuffix(".json") {
            let url = Self.dir(dir, "requests").appendingPathComponent(n)
            let when = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? now
            if now.timeIntervalSince(when) > staleAfter { try? fm.removeItem(at: url); continue }
            if fm.fileExists(atPath: Self.dir(dir, "responses").appendingPathComponent(n).path) { continue }
            if let d = fm.contents(atPath: url.path), let r = try? JSONCoding.decoder().decode(SecretRelayRequest.self, from: d) { out.append((when, r)) }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }

    public static func respond(to request: SecretRelayRequest, with response: SecretRelayResponse, in dir: URL, fileManager fm: FileManager = .default) {
        try? fm.createDirectory(at: Self.dir(dir, "responses"), withIntermediateDirectories: true)
        if let d = try? JSONCoding.lineEncoder().encode(response) {
            try? d.write(to: Self.dir(dir, "responses").appendingPathComponent(request.id + ".json"), options: .atomic)
        }
    }
}

/// The `move_secret` tool as bots see it.
public enum SecretRelayTool {
    public static let name = "move_secret"

    public static var schema: [String: Any] {
        let s = "string"
        return [
            "name": name,
            "description": "Copy a secret key from one service to another without seeing it: the app reads it and writes it itself. Use this instead of reading keys with a CLI. Now: Supabase project key → Vercel project environment variable. You get back done, the names and a short fingerprint, never the value. Needs Full freedom in the group.",
            "inputSchema": ["type": "object", "properties": [
                "from_project": ["type": s, "description": "Supabase project ref (the subdomain of its URL, 20 characters)"],
                "key": ["type": s, "enum": SecretRelayPolicy.supabaseKeys, "description": "Which Supabase key"],
                "to_project": ["type": s, "description": "Vercel project name or id"],
                "name": ["type": s, "description": "The environment variable to set, e.g. SUPABASE_SERVICE_ROLE_KEY"],
                "targets": ["type": "array", "items": ["type": s, "enum": SecretRelayPolicy.vercelTargets], "description": "Default: all three"],
                "team_id": ["type": s, "description": "Vercel team id (team_…), if the project belongs to a team"],
            ] as [String: Any], "required": ["from_project", "key", "to_project", "name"]] as [String: Any],
        ]
    }

    public static func call(_ args: [String: Any], dir: URL, token: String, timeout: TimeInterval = 90,
                            sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> (text: String, isError: Bool) {
        func str(_ k: String) -> String { ((args[k] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let req = SecretRelayRequest(token: token, pid: ProcessInfo.processInfo.processIdentifier, fromProject: str("from_project"), key: str("key"),
                                     toProject: str("to_project"), name: str("name"), targets: args["targets"] as? [String],
                                     teamId: str("team_id").isEmpty ? nil : str("team_id"))
        let res = SecretRelayIPC.submit(req, in: dir, timeout: timeout, sleep: sleep)
        return (res.text, !res.ok)
    }
}
