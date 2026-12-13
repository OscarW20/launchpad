import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sume (api.sume.com) for bots: make pictures with its image models. The app makes every call, with the key from the Keychain, and
/// hands the bot only what it needs: a file path in its own folder, the job id, the model and what it cost. The key never goes into the
/// bot's environment, its tool output, a file or a log, and anything Sume says back is cut down and scrubbed before a bot sees it.
/// Request/response shapes follow the client in the our-story site (`apps/web/engine/src/lib/sume.ts`): `POST /image-router/generate`
/// (async, idempotency-key), `GET /jobs/<id>/status`, `GET /jobs/<id>/result` (artifacts), `POST /files/upload`.

public struct SumeRequest: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var token: String
    /// The tool process's id (checked against the run's process tree, like the other bridges).
    public var pid: Int32?
    /// "models", "generate", "status" or "result"
    public var action: String
    public var prompt: String?
    public var model: String?
    public var aspect: String?
    public var references: [String]
    /// status / result: a job id from `generate`
    public var job: String?
    public var name: String?
    /// generate: model-specific settings as a JSON object (text), passed straight through. models: a word to search for.
    public var inputs: String?
    public var query: String?

    public init(id: String = UUID().uuidString.lowercased(), token: String, pid: Int32? = nil, action: String, prompt: String? = nil,
                model: String? = nil, aspect: String? = nil, references: [String] = [], job: String? = nil, name: String? = nil,
                inputs: String? = nil, query: String? = nil) {
        self.inputs = inputs; self.query = query
        self.id = id; self.token = token; self.pid = pid; self.action = action; self.prompt = prompt; self.model = model
        self.aspect = aspect; self.references = references; self.job = job; self.name = name
    }
}

public struct SumeResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var text: String
    public init(ok: Bool, text: String) { self.ok = ok; self.text = text }
}

public enum SumePolicy {
    public static let defaultModel = "nano-banana-pro"
    /// Used when Sume's own list can't be fetched: the one model we know the request shape of. Any other id is still passed on.
    public static let fallbackModels: [(id: String, note: String)] = [
        ("nano-banana-pro", "Nano Banana Pro: the poster and scene model (2K PNG, up to 8 reference pictures)"),
    ]
    public static func validModelId(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/-]{1,100}$"#, options: .regularExpression) != nil }
    public static let maxInputsBytes = 8000
    static let videoWords = ["seedance", "wan-", "veo", "kling", "sora", "hailuo", "video", "runway", "luma", "pika", "genjutsu"]
    public static let aspects = ["1:1", "2:3", "3:2", "3:4", "4:3", "4:5", "5:4", "9:16", "16:9", "21:9"]
    public static let maxPrompt = 4000
    public static let maxReferences = 4
    public static let maxReferenceBytes = 10 * 1024 * 1024
    /// Pictures one run may start: a bot that loops can't empty the account.
    public static let maxStartsPerRun = 6
    public static let maxResultBytes = 250 * 1024 * 1024
    public static let referenceTypes: [String: String] = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp"]

    static func problem(_ r: SumeRequest) -> String? {
        switch r.action {
        case "models": return nil
        case "generate":
            let p = (r.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if p.isEmpty { return "Say what to draw (prompt)." }
            if p.count > maxPrompt { return "Keep the prompt under \(maxPrompt) characters." }
            if let m = r.model, !validModelId(m) { return "That isn't a model id. Use action models to see them." }
            if let i = r.inputs {
                guard i.utf8.count <= maxInputsBytes, let o = (try? JSONSerialization.jsonObject(with: Data(i.utf8))) as? [String: Any] else { return "inputs must be a JSON object (under \(maxInputsBytes) characters)." }
                if o.keys.contains(where: { ["prompt", "model", "mode"].contains($0) }) { return "Set prompt and model with their own fields, not in inputs." }
            }
            if let a = r.aspect, !aspects.contains(a) { return "Aspect must be one of: " + aspects.joined(separator: ", ") + "." }
            if r.references.count > maxReferences { return "Use at most \(maxReferences) reference pictures." }
            return nil
        case "status", "result":
            guard let j = r.job, j.range(of: #"^[A-Za-z0-9._:-]{4,120}$"#, options: .regularExpression) != nil else { return "Give the job id that generate returned." }
            return nil
        default: return "Unknown action. Use models, generate, status or result."
        }
    }

    /// A file name for a saved picture: letters, digits and dashes only, and always inside the folder.
    static func safeName(_ s: String?, fallback: String) -> String {
        let cleaned = (s ?? "").lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }
        let name = String(cleaned).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return name.isEmpty ? fallback : String(name.prefix(48))
    }
}

public final class SumeService: @unchecked Sendable {
    public static let base = "https://api.sume.com/v1"
    static let timeout: TimeInterval = 30

    private let http: RelayHTTP
    private let key: @Sendable () -> String?
    private let authorize: @Sendable (SumeRequest) -> BrowserOwner?
    /// The folder pictures are saved in for this run's bot (inside its own folders, so `post_image` can show them).
    private let outputDirectory: @Sendable (SumeRequest) -> URL?
    private let ownRoots: @Sendable (SumeRequest) -> [String]
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let lock = NSLock()
    private var starts: [String: Int] = [:]

    public init(http: RelayHTTP, key: @escaping @Sendable () -> String?, authorize: @escaping @Sendable (SumeRequest) -> BrowserOwner?,
                outputDirectory: @escaping @Sendable (SumeRequest) -> URL?, ownRoots: @escaping @Sendable (SumeRequest) -> [String],
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.http = http; self.key = key; self.authorize = authorize; self.outputDirectory = outputDirectory; self.ownRoots = ownRoots; self.sleep = sleep
    }

    public static func processTreeAuthorizer(broker: BrowserBroker, parentOf: @escaping @Sendable (Int32) -> Int32?) -> @Sendable (SumeRequest) -> BrowserOwner? {
        { r in broker.owner(forToken: r.token, peerPid: r.pid, parentOf: parentOf) }
    }

    private func cut(_ text: String, _ secret: String) -> String { String(SecretRelayPolicy.scrub(text, values: [secret]).prefix(240)) }

    public func handle(_ r: SumeRequest, waitSeconds: TimeInterval = 90) async -> SumeResponse {
        guard authorize(r) != nil else { return .init(ok: false, text: "Sume isn't available to this run.") }
        if let p = SumePolicy.problem(r) { return .init(ok: false, text: p) }
        guard let key = key(), !key.isEmpty else {
            return r.action == "models"
                ? .init(ok: true, text: "Launchpad has no Sume key yet, so I can't fetch Sume's list. Known: " + SumePolicy.fallbackModels.map(\.id).joined(separator: ", ") + ". Ask the user to add the key in Settings › Apps › Sume (never in the chat).")
                : .init(ok: false, text: "Launchpad has no Sume key yet. Ask the user to add it in Settings › Apps › Sume (never in the chat).")
        }
        switch r.action {
        case "models": return await models(r, key: key)
        case "generate": return await generate(r, key: key, waitSeconds: waitSeconds)
        case "status": return await status(r.job!, key: key, save: nil, request: r, waitSeconds: 0)
        default: return await status(r.job!, key: key, save: r.name, request: r, waitSeconds: 0, forceSave: true)
        }
    }

    // MARK: Calls

    private func request(_ path: String, method: String = "GET", body: Data? = nil, contentType: String = "application/json", key: String,
                         idempotency: String? = nil) -> URLRequest {
        var req = URLRequest(url: URL(string: Self.base + path)!)
        req.httpMethod = method
        req.timeoutInterval = Self.timeout
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if body != nil { req.setValue(contentType, forHTTPHeaderField: "Content-Type"); req.httpBody = body }
        if let idempotency { req.setValue(idempotency, forHTTPHeaderField: "idempotency-key") }
        return req
    }

    private func json(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    private func errorText(_ status: Int, _ body: Data, key: String) -> String {
        let message = ((json(body)?["error"] as? [String: Any])?["message"] as? String) ?? ""
        let clean = cut(message, key)
        switch status {
        case 401, 403: return "Sume refused the key (\(status)). Ask the user to check it in Settings › Apps › Sume."
        case 402: return "Sume says the account is out of credits (402)."
        case 429: return "Sume says too many requests (429). Try again in a minute."
        default: return "Sume answered \(status)" + (clean.isEmpty ? "." : ": \(clean)")
        }
    }

    private func upload(_ path: String, key: String, roots: [String]) async -> (url: String?, problem: String?) {
        let fm = FileManager.default
        let resolved = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let inside = roots.contains { r in let root = URL(fileURLWithPath: r).resolvingSymlinksInPath().path; return resolved.path.hasPrefix(root + "/") }
        guard inside else { return (nil, "\((path as NSString).lastPathComponent) isn't in your own folders.") }
        guard let type = SumePolicy.referenceTypes[resolved.pathExtension.lowercased()] else { return (nil, "References must be png, jpg or webp pictures.") }
        if let why = WebPaneService.checkUploadPath(resolved.path, unrestricted: false, fileManager: fm) { return (nil, why) }
        guard let data = fm.contents(atPath: resolved.path), data.count <= SumePolicy.maxReferenceBytes else { return (nil, "\(resolved.lastPathComponent) is missing or over \(SumePolicy.maxReferenceBytes / 1_048_576) MB.") }
        let name = SumePolicy.safeName(resolved.deletingPathExtension().lastPathComponent, fallback: "ref") + "." + resolved.pathExtension.lowercased()
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))
        let q = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "ref"
        do {
            let (status, body) = try await http.send(request("/files/upload?filename=\(q)", method: "POST", body: data, contentType: type, key: key))
            guard (200..<300).contains(status), let url = (json(body)?["data"] as? [String: Any])?["public_url"] as? String, url.hasPrefix("https://") else {
                return (nil, "Sume couldn't take the reference picture (\(status)).")
            }
            return (url, nil)
        } catch { return (nil, "Couldn't reach Sume.") }
    }

    private func generate(_ r: SumeRequest, key: String, waitSeconds: TimeInterval) async -> SumeResponse {
        lock.lock()
        let used = starts[r.token, default: 0]
        if used >= SumePolicy.maxStartsPerRun { lock.unlock(); return .init(ok: false, text: "That's \(SumePolicy.maxStartsPerRun) pictures in this reply. Ask the user before making more: each one costs credits.") }
        starts[r.token] = used + 1
        lock.unlock()
        let model = r.model ?? SumePolicy.defaultModel
        let list = await catalogue(key: key)
        var video = SumePolicy.videoWords.contains { model.lowercased().contains($0) }
        if let list {
            guard let m = list.first(where: { $0.id == model }) else {
                let near = list.filter { $0.id.contains(model.lowercased()) || model.lowercased().contains($0.id) }.prefix(5).map(\.id)
                return .init(ok: false, text: "Sume has no model \"\(model)\"." + (near.isEmpty ? "" : " Did you mean: " + near.joined(separator: ", ") + "?") + " Use action models to see them.")
            }
            video = m.modality == "video"
        }
        var urls: [String] = []
        for ref in r.references {
            let (url, why) = await upload(ref, key: key, roots: ownRoots(r))
            guard let url else { return .init(ok: false, text: why ?? "Couldn't use that reference.") }
            urls.append(url)
        }
        var body: [String: Any] = ["mode": "async", "model": model, "prompt": (r.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)]
        if let a = r.aspect { body["aspect_ratio"] = a }
        if video {
            if !urls.isEmpty { body["reference_image_urls"] = urls }
        } else {
            body["aspect_ratio"] = r.aspect ?? "1:1"; body["num_images"] = 1
            if model == SumePolicy.defaultModel { body["resolution"] = "2K"; body["output_format"] = "png" }
            if !urls.isEmpty { body["image_urls"] = urls }
        }
        if let i = r.inputs, let o = (try? JSONSerialization.jsonObject(with: Data(i.utf8))) as? [String: Any] { for (k, v) in o { body[k] = v } }
        let id: String
        do {
            let data = try JSONSerialization.data(withJSONObject: body)
            let (status, resp) = try await http.send(request(video ? "/video-router/generate" : "/image-router/generate", method: "POST", body: data, key: key, idempotency: r.id))
            guard (200..<300).contains(status), let job = ((json(resp)?["data"] as? [String: Any])?["job"] as? [String: Any])?["id"] as? String else {
                return .init(ok: false, text: errorText(status, resp, key: key))
            }
            id = job
        } catch { return .init(ok: false, text: "Couldn't reach Sume.") }
        // Wait for it a while: most pictures are done within a minute. Otherwise the bot is given the job id to check later.
        var waited: TimeInterval = 0
        while waited < waitSeconds {
            await sleep(3); waited += 3
            let got = await status(id, key: key, save: r.name, request: r, waitSeconds: 0, model: model, quiet: true)
            if got.ok || !got.text.hasPrefix("Still working") { return got }
        }
        return .init(ok: true, text: "Started picture job \(id) on \(model); it's still being made. Check it with action \"status\" and job \"\(id)\" in a minute (it costs nothing to check).")
    }

    private func status(_ job: String, key: String, save name: String?, request r: SumeRequest, waitSeconds: TimeInterval, model: String? = nil,
                        quiet: Bool = false, forceSave: Bool = false) async -> SumeResponse {
        do {
            let (st, body) = try await http.send(request("/jobs/\(job)/status", key: key))
            guard (200..<300).contains(st), let d = json(body)?["data"] as? [String: Any] else {
                return st == 404 ? .init(ok: false, text: "Sume has no job \(job).") : .init(ok: false, text: errorText(st, body, key: key))
            }
            let jobInfo = d["job"] as? [String: Any]
            let state = String((d["sume_status"] as? String) ?? (d["status"] as? String) ?? (jobInfo?["status"] as? String) ?? "").lowercased()
            if state == "nsfw" { return .init(ok: false, text: "Sume's content check turned that picture down. Asking again with the same prompt won't help; change what's asked.") }
            if ["failed", "canceled", "cancelled"].contains(state) {
                let e = (d["error"] as? [String: Any]) ?? (jobInfo?["error"] as? [String: Any])
                return .init(ok: false, text: "The picture failed: " + cut((e?["message"] as? String) ?? state, key))
            }
            guard state == "completed" else { return .init(ok: false, text: "Still working on \(job) (\(state.isEmpty ? "queued" : state)).") }
            let (rs, rb) = try await http.send(request("/jobs/\(job)/result", key: key))
            guard (200..<300).contains(rs), let rd = json(rb)?["data"] as? [String: Any] else { return .init(ok: false, text: errorText(rs, rb, key: key)) }
            let result = rd["result"] as? [String: Any]
            let artifacts = (result?["artifacts"] as? [[String: Any]]) ?? (rd["artifacts"] as? [[String: Any]]) ?? []
            guard let art = artifacts.first(where: { ($0["url"] as? String)?.hasPrefix("https://") == true }), let urlString = art["url"] as? String, let url = URL(string: urlString) else {
                return .init(ok: false, text: "It finished without a picture.")
            }
            guard let dir = outputDirectory(r) else { return .init(ok: false, text: "No folder to save the picture in.") }
            // The picture's own link is fetched without the key: it is Sume's file host, not its API.
            var fetch = URLRequest(url: url); fetch.timeoutInterval = 120
            let (fs, data) = try await http.send(fetch)
            guard (200..<300).contains(fs), !data.isEmpty, data.count <= SumePolicy.maxResultBytes else { return .init(ok: false, text: "The finished picture couldn't be fetched (\(fs)). Try \"result\" again in a moment.") }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = Self.fileExtension(contentType: art["content_type"] as? String, type: art["type"] as? String, url: url)
            let file = dir.appendingPathComponent(SumePolicy.safeName(name, fallback: "sume-" + String(job.suffix(8))) + "." + ext)
            try data.write(to: file, options: .atomic)
            return .init(ok: true, text: "Saved \(file.path)" + Self.costNote(in: d, rd) + ". Pictures can be shown in the chat with post_image (path above).")
        } catch { return .init(ok: false, text: "Couldn't reach Sume.") }
    }

    static func fileExtension(contentType: String?, type: String?, url: URL) -> String {
        let c = (contentType ?? "").lowercased(), t = (type ?? "").lowercased(), u = url.pathExtension.lowercased()
        if c.contains("mp4") || t == "video" || u == "mp4" { return "mp4" }
        if c.contains("webm") || u == "webm" { return "webm" }
        if c.contains("quicktime") || u == "mov" { return "mov" }
        if c.contains("jpeg") || u == "jpg" || u == "jpeg" { return "jpg" }
        if c.contains("webp") || u == "webp" { return "webp" }
        return "png"
    }

    // MARK: Sume's own list of models

    struct ModelInfo: Sendable { var id: String; var name: String; var modality: String; var note: String }
    private var cached: (at: Date, list: [ModelInfo])?
    static let cacheSeconds: TimeInterval = 600

    /// Sume's live list (cached about 10 minutes), or nil when it can't be fetched or read: then any well-formed model id is passed on.
    func catalogue(key: String) async -> [ModelInfo]? {
        lock.lock(); let hit = cached; lock.unlock()
        if let hit, Date().timeIntervalSince(hit.at) < Self.cacheSeconds { return hit.list }
        guard let (st, body) = try? await http.send(request("/models", key: key)), (200..<300).contains(st), let root = (try? JSONSerialization.jsonObject(with: body)) else { return nil }
        let d = (root as? [String: Any])?["data"] ?? root
        let array = (d as? [[String: Any]]) ?? ((d as? [String: Any]).flatMap { ($0["models"] ?? $0["items"] ?? $0["data"]) as? [[String: Any]] })
        guard let array else { return nil }
        let list: [ModelInfo] = array.compactMap { m in
            guard let id = m["id"] as? String, SumePolicy.validModelId(id) else { return nil }
            let modality = ((m["modality"] as? String) ?? (m["type"] as? String) ?? "").lowercased()
            return ModelInfo(id: id, name: (m["name"] as? String) ?? id, modality: modality.isEmpty ? (SumePolicy.videoWords.contains { id.lowercased().contains($0) } ? "video" : "image") : modality,
                             note: Self.priceNote(m["pricing"] as? [String: Any]))
        }
        guard !list.isEmpty else { return nil }
        lock.lock(); cached = (Date(), list); lock.unlock()
        return list
    }

    static func priceNote(_ p: [String: Any]?) -> String {
        guard let p else { return "" }
        func first(_ k: String) -> String? {
            if let d = p[k] as? [String: Any] {
                let nums = d.compactMap { (key, v) -> (String, Double)? in ((v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init)).map { (key, $0) } }
                if let low = nums.min(by: { $0.1 < $1.1 }) { return String(format: "%@ %g", low.0, low.1) }
            }
            if let n = (p[k] as? NSNumber) { return String(format: "%g", n.doubleValue) }
            return nil
        }
        if let c = first("credits_per_second_by_resolution") { return "from " + c + " credits/s" }
        if let c = first("credits_per_image") ?? first("credits") ?? first("credits_per_unit") { return c + " credits" }
        if let u = first("usd_per_second_by_resolution") { return "from $" + u + "/s" }
        if let b = p["basis"] as? String { return b.replacingOccurrences(of: "_", with: " ") }
        return ""
    }

    private func models(_ r: SumeRequest, key: String) async -> SumeResponse {
        guard var list = await catalogue(key: key) else {
            return .init(ok: true, text: "Sume's list isn't available right now. Known: " + SumePolicy.fallbackModels.map { "\($0.id) (\($0.note))" }.joined(separator: "; ")
                         + ". Any other model id is passed on to Sume as given, and Sume says if it doesn't exist.")
        }
        if let q = r.query?.lowercased(), !q.isEmpty { list = list.filter { ($0.id + " " + $0.name + " " + $0.modality).lowercased().contains(q) } }
        let lines = list.prefix(80).map { "- \($0.id) [\($0.modality)]" + ($0.note.isEmpty ? "" : " " + $0.note) }
        return .init(ok: true, text: "\(list.count) models" + (list.count > 80 ? " (first 80: add query to narrow)" : "") + ":\n" + lines.joined(separator: "\n")
                     + "\nPass the id as model. Image aspects: " + SumePolicy.aspects.joined(separator: ", ") + ". Model-specific settings go in inputs (a JSON object). Cost comes back with each result.")
    }

    /// The cost, when Sume reports one (credits and/or dollars), searched in the usual places.
    static func costNote(in objects: [String: Any]...) -> String {
        for o in objects {
            let flat = [o, o["job"] as? [String: Any], o["result"] as? [String: Any], o["billing"] as? [String: Any], o["usage"] as? [String: Any]].compactMap { $0 }
            for f in flat {
                let credits = ["credits_charged", "credits", "cost_credits", "charged_credits"].compactMap { (f[$0] as? NSNumber)?.doubleValue }.first
                let usd = ["usd", "cost_usd", "charged_usd"].compactMap { k -> Double? in (f[k] as? NSNumber)?.doubleValue ?? (f[k] as? String).flatMap(Double.init) }.first
                if credits != nil || usd != nil {
                    var parts: [String] = []
                    if let c = credits { parts.append(String(format: "%g credits", c)) }
                    if let u = usd { parts.append(String(format: "about $%.3f", u)) }
                    return " (cost: " + parts.joined(separator: ", ") + ")"
                }
            }
        }
        return " (Sume didn't report a cost; check the Sume dashboard)"
    }
}

/// The folder the `sume` tool (in the bot's process) and the app talk through: one request file, one answer file. Requests carry no key.
public enum SumeIPC {
    static func dir(_ d: URL, _ sub: String) -> URL { d.appendingPathComponent(sub, isDirectory: true) }

    public static func submit(_ request: SumeRequest, in dir: URL, timeout: TimeInterval = 170, fileManager fm: FileManager = .default,
                              sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }, now: () -> Date = Date.init) -> SumeResponse {
        try? fm.createDirectory(at: Self.dir(dir, "requests"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.dir(dir, "responses"), withIntermediateDirectories: true)
        let name = request.id + ".json"
        let reqURL = Self.dir(dir, "requests").appendingPathComponent(name), resURL = Self.dir(dir, "responses").appendingPathComponent(name)
        guard let data = try? JSONCoding.lineEncoder().encode(request), (try? data.write(to: reqURL, options: .atomic)) != nil else {
            return .init(ok: false, text: "Couldn't reach the app.")
        }
        let deadline = now().addingTimeInterval(timeout)
        while now() < deadline {
            if let d = fm.contents(atPath: resURL.path), let res = try? JSONCoding.decoder().decode(SumeResponse.self, from: d) {
                try? fm.removeItem(at: resURL); try? fm.removeItem(at: reqURL)
                return res
            }
            sleep(0.3)
        }
        try? fm.removeItem(at: reqURL)
        return .init(ok: false, text: "The app didn't answer in time. If the picture was started, check it with action \"status\".")
    }

    public static func pending(in dir: URL, staleAfter: TimeInterval = 600, fileManager fm: FileManager = .default, now: Date = Date()) -> [SumeRequest] {
        guard let names = try? fm.contentsOfDirectory(atPath: Self.dir(dir, "requests").path) else { return [] }
        var out: [(Date, SumeRequest)] = []
        for n in names where n.hasSuffix(".json") {
            let url = Self.dir(dir, "requests").appendingPathComponent(n)
            let when = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? now
            if now.timeIntervalSince(when) > staleAfter { try? fm.removeItem(at: url); continue }
            if fm.fileExists(atPath: Self.dir(dir, "responses").appendingPathComponent(n).path) { continue }
            if let d = fm.contents(atPath: url.path), let r = try? JSONCoding.decoder().decode(SumeRequest.self, from: d) { out.append((when, r)) }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }

    public static func respond(to request: SumeRequest, with response: SumeResponse, in dir: URL, fileManager fm: FileManager = .default) {
        try? fm.createDirectory(at: Self.dir(dir, "responses"), withIntermediateDirectories: true)
        if let d = try? JSONCoding.lineEncoder().encode(response) {
            try? d.write(to: Self.dir(dir, "responses").appendingPathComponent(request.id + ".json"), options: .atomic)
        }
    }
}

/// The `sume` tool as bots see it.
public enum SumeTool {
    public static let name = "sume"

    public static var schema: [String: Any] {
        let s = "string"
        return [
            "name": name,
            "description": "Make pictures and videos with Sume's models (50+: images, video). The app makes the call and keeps the key; you never see it. Actions: models (Sume's live list; query narrows it), generate (prompt, model, optional aspect, inputs = model-specific settings as an object, references = pictures in your own folders, name = file name; waits up to about 90 s and returns the saved path and what it cost, or a job id), status (job), result (job: saves a finished picture). Each result costs credits, so make only what was asked for (at most 6 per reply) and show pictures with post_image. Results (png, jpg or mp4) are saved in your workspace/sume folder.",
            "inputSchema": ["type": "object", "properties": [
                "action": ["type": s, "enum": ["models", "generate", "status", "result"]],
                "prompt": ["type": s, "description": "generate: what to draw"],
                "model": ["type": s, "description": "generate: a model id from models; default nano-banana-pro (images)"],
                "inputs": ["type": "object", "description": "generate: extra model-specific settings (resolution, duration, ...), sent as they are"],
                "query": ["type": s, "description": "models: a word to search for, e.g. seedance or video"],
                "aspect": ["type": s, "enum": SumePolicy.aspects, "description": "generate: default 1:1; posters are 2:3"],
                "references": ["type": "array", "items": ["type": s], "maxItems": 4, "description": "generate: full paths of reference pictures (png, jpg, webp) in your own folders"],
                "name": ["type": s, "description": "generate/result: a short file name, letters and dashes"],
                "job": ["type": s, "description": "status/result: the job id"],
            ] as [String: Any], "required": ["action"]] as [String: Any],
        ]
    }

    public static func call(_ args: [String: Any], dir: URL, token: String, timeout: TimeInterval = 170,
                            sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> (text: String, isError: Bool) {
        func str(_ k: String) -> String? { (args[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let refs = ((args["references"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
        let req = SumeRequest(token: token, pid: ProcessInfo.processInfo.processIdentifier, action: (args["action"] as? String ?? "").lowercased(),
                              prompt: str("prompt"), model: str("model"), aspect: str("aspect"), references: refs, job: str("job"), name: str("name"),
                              inputs: (args["inputs"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.map { String(decoding: $0, as: UTF8.self) }, query: str("query"))
        let res = SumeIPC.submit(req, in: dir, timeout: timeout, sleep: sleep)
        return (res.text, !res.ok)
    }
}
