import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What the app's built-in browser (a WKWebView pane) has to be able to do. The app implements it; `WebPaneService` is what bots reach.
/// `readPage`, `click` and `type` run `WebPaneScripts` in the page's own content world.
public protocol WebPaneHost: AnyObject, Sendable {
    func openTab(url: URL) async throws -> String
    func navigate(tab: String, to url: URL) async throws
    func readPage(tab: String) async throws -> String
    func click(tab: String, ref: String) async throws -> String
    func type(tab: String, ref: String, text: String, submit: Bool) async throws -> String
    func screenshot(tab: String) async throws -> Data
    func closeTab(_ tab: String) async
    func tabExists(_ tab: String) async -> Bool
    func info(tab: String) async -> (title: String, url: String)
    /// The rest of what a bot can do (evaluate, press, scroll, hover, select, upload, back, forward, reload, wait, dialog,
    /// download, and `read` with options). `opts` carries the request's extra fields. The default says it isn't supported.
    func perform(tab: String, action: String, opts: [String: String], owner: BrowserOwner) async throws -> WebPaneResponse
}

public extension WebPaneHost {
    func perform(tab: String, action: String, opts: [String: String], owner: BrowserOwner) async throws -> WebPaneResponse {
        .init(ok: false, text: "This browser can't do \(action).")
    }
}

/// One call from a bot's `webpane` tool, as written to the bridge folder.
public struct WebPaneRequest: Codable, Equatable, Sendable {
    public var id: String
    /// The run's token (`BrowserBroker.issueToken`): who is asking comes from this, never from a name the bot supplies.
    public var token: String
    public var action: String
    public var tab: String?
    public var url: String?
    public var ref: String?
    public var text: String?
    public var submit: Bool?
    /// The tool process's own id (set by the tool). The app checks it sits inside the run the token was issued to.
    public var pid: Int32?
    /// Extra fields for the newer actions (selector, script, key, direction, amount, path, kind, timeout, max_refs, accept, …), as text.
    public var opts: [String: String]?
    public init(id: String = UUID().uuidString, token: String, action: String, tab: String? = nil, url: String? = nil,
                ref: String? = nil, text: String? = nil, submit: Bool? = nil, pid: Int32? = nil, opts: [String: String]? = nil) {
        self.pid = pid
        self.opts = opts
        self.id = id; self.token = token; self.action = action; self.tab = tab; self.url = url; self.ref = ref; self.text = text; self.submit = submit
    }
}

public struct WebPaneResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var text: String
    public var png: Data?
    public init(ok: Bool, text: String, png: Data? = nil) { self.ok = ok; self.text = text; self.png = png }
}

/// What a bot may do in the built-in browser, and the checks around it. The same ownership rules as the Chrome broker: a bot lists,
/// drives and closes only tabs it opened; another bot's tab is refused as if it didn't exist; a locked browser or a pinned tab is
/// respected. `broker` should be its own `BrowserBroker` (the pane's tabs aren't Chrome tabs, so Chrome's liveness checks mustn't see them).
public final class WebPaneService: @unchecked Sendable {
    public static let actions = ["tabs", "open", "goto", "read", "click", "type", "screenshot", "close",
                                 "evaluate", "press", "scroll", "hover", "select", "upload", "back", "forward", "reload", "wait", "dialog", "download"]
    /// The actions run by the host's `perform`.
    static let extended: Set<String> = ["evaluate", "press", "scroll", "hover", "select", "upload", "back", "forward", "reload", "wait", "dialog", "download"]
    public static let maxScriptCharacters = 20_000

    /// A file a bot may hand to a page's upload box: an absolute path to a regular file that isn't Launchpad's own data or a
    /// place secrets live. (A page can send it anywhere, so this is the same line the guard draws for reading.)
    /// `unrestricted` (the Settings switch): any file is fine, whatever it holds.
    public static func checkUploadPath(_ raw: String, unrestricted: Bool = false, fileManager fm: FileManager = .default) -> String? {
        let path = (raw as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return "Give the full path of the file, starting with /." }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else { return "There's no file at that path." }
        if unrestricted { return nil }
        let parts = resolved.split(separator: "/").map(String.init)
        let secretFolders: Set<String> = [".launchpad", ".ssh", ".aws", ".gnupg", ".kube", ".docker", "Keychains", ".config", ".netrc"]
        if parts.contains(where: { secretFolders.contains($0) }) { return "That file is in a protected place, so it can't be uploaded." }
        if let name = parts.last, name == ".env" || name.hasPrefix(".env.") || name.hasSuffix(".pem") || name.hasSuffix(".key") {
            return "That looks like a secret file, so it can't be uploaded."
        }
        return nil
    }
    public static let maxTabsPerOwner = 8
    public static let maxTypedCharacters = 4000
    public static let maxURLLength = 2048
    public static let maxUnrestrictedURLLength = 200_000
    public static let foreignTab = "Not found: that tab isn't yours (or it's closed). Use `tabs` to see yours."

    private let broker: BrowserBroker
    private let host: WebPaneHost
    private let authorize: @Sendable (WebPaneRequest) -> BrowserOwner?
    /// The Settings switch "Unrestricted built-in browser": when on, file:, data: and javascript: addresses and any upload file are
    /// allowed. The app's browser-control port is never allowed. Read on every request, so flipping it applies at once. Tab ownership never depends on it.
    private let unrestricted: @Sendable () -> Bool

    /// `authorize`: who is asking, from the request (nil = refused). Use `processTreeAuthorizer` in the app.
    public init(broker: BrowserBroker, host: WebPaneHost, unrestricted: @escaping @Sendable () -> Bool = { false },
                authorize: @escaping @Sendable (WebPaneRequest) -> BrowserOwner?) {
        self.broker = broker; self.host = host; self.authorize = authorize; self.unrestricted = unrestricted
    }

    /// Token only (tests, and anywhere there's no process to check).
    public convenience init(broker: BrowserBroker, host: WebPaneHost, unrestricted: @escaping @Sendable () -> Bool = { false },
                            ownerForToken: @escaping @Sendable (String) -> BrowserOwner?) {
        self.init(broker: broker, host: host, unrestricted: unrestricted, authorize: { ownerForToken($0.token) })
    }

    /// The token must be one issued to a run, bound to that run's engine process (`BrowserBroker.bind`), and the tool process that
    /// sent the request must be that engine or below it. A request with no process id, or one that isn't inside the run, is refused.
    /// Limit: the process id is reported by the tool itself, so this stops a copied token being used from another bot's own
    /// processes, not a bot that also lies about its id; a socket with peer credentials would close that.
    public static func processTreeAuthorizer(broker: BrowserBroker, parentOf: @escaping @Sendable (Int32) -> Int32?) -> @Sendable (WebPaneRequest) -> BrowserOwner? {
        { r in broker.owner(forToken: r.token, peerPid: r.pid, parentOf: parentOf) }
    }

    /// Only web pages: no files, scripts, data pages, or the app's own browser-debugging port.
    /// With `unrestricted`, file:, data:, javascript: and about: addresses are fine too (and long ones, for data: pages). The
    /// browser-control port is refused either way.
    public static func checkURL(_ raw: String, unrestricted: Bool = false) -> (url: URL?, problem: String?) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = unrestricted ? maxUnrestrictedURLLength : maxURLLength
        guard !s.isEmpty, s.count <= limit else { return (nil, "Give a web address (https://…), up to \(limit) characters.") }
        if unrestricted {
            guard let u = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(.urlPathAllowed).union(CharacterSet(charactersIn: ":/?#[]@!$&'()*+,;=%"))) ?? ""),
                  let scheme = u.scheme?.lowercased(), ["http", "https", "file", "data", "javascript", "about"].contains(scheme) else {
                return (nil, "That isn't an address a browser can open (http, https, file, data, javascript or about).")
            }
            // Web addresses still get the normal checks below, so the browser-control port stays closed. (It would let a page list,
            // close and raise every other bot's tabs, and your pinned ones, with plain page loads.)
            if !["http", "https"].contains(scheme) { return (u, nil) }
        }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = u.host, !host.isEmpty else {
            return (nil, "Only http and https addresses can be opened.")
        }
        if let port = u.port, port == SharedBrowser.defaultPort, ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"].contains(host.lowercased()) {
            return (nil, "That address is the app's own browser-control port, which bots can't open.")
        }
        return (u, nil)
    }

    /// Every address `host` points to, as numbers (`getaddrinfo`, so odd spellings such as 127.1, 0x7f000001, 2130706433 and
    /// IPv6 forms come out as what they are, and a name like 127.0.0.1.nip.io comes out as the address it resolves to).
    /// Empty if it doesn't resolve.
    public static func resolveAddresses(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(list) }
        var out: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            var buffer = [CChar](repeating: 0, count: 64)
            if let addr = ai.pointee.ai_addr {
                if ai.pointee.ai_family == AF_INET {
                    addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                        var a = p.pointee.sin_addr
                        if inet_ntop(AF_INET, &a, &buffer, socklen_t(buffer.count)) != nil { out.append(String(cString: buffer)) }
                    }
                } else if ai.pointee.ai_family == AF_INET6 {
                    addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                        var a = p.pointee.sin6_addr
                        if inet_ntop(AF_INET6, &a, &buffer, socklen_t(buffer.count)) != nil { out.append(String(cString: buffer)) }
                    }
                }
            }
            cursor = ai.pointee.ai_next
        }
        return out
    }

    /// How a browser reads a host written as numbers (the URL standard): 1 to 4 parts, each decimal, hex (0x…) or octal (leading 0),
    /// the last part filling the rest. So 127.1, 0x7f000001, 2130706433 and 0177.0.0.1 are all 127.0.0.1. Nil if it isn't that kind
    /// of host. (The system resolver reads some of these differently, so the browser's reading is checked first.)
    public static func browserIPv4(_ host: String) -> String? {
        var parts = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.last == "" { parts.removeLast() }
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [UInt64] = []
        for part in parts {
            guard !part.isEmpty else { return nil }
            var text = Substring(part), radix = 10
            if text.hasPrefix("0x") || text.hasPrefix("0X") { text = text.dropFirst(2); radix = 16 }
            else if text.count > 1, text.hasPrefix("0") { text = text.dropFirst(); radix = 8 }
            if text.isEmpty { numbers.append(0); continue }
            guard let n = UInt64(text, radix: radix) else { return nil }
            numbers.append(n)
        }
        let last = numbers.removeLast()
        guard numbers.allSatisfy({ $0 < 256 }), last < (UInt64(1) << UInt64(8 * (5 - parts.count))) else { return nil }
        var value = last
        for (i, n) in numbers.enumerated() { value += n << UInt64(8 * (3 - i)) }
        return "\(value >> 24 & 255).\(value >> 16 & 255).\(value >> 8 & 255).\(value & 255)"
    }

    /// Is this numeric address this machine (127.0.0.0/8, 0.0.0.0, ::1, ::, or one of those inside an IPv6 wrapper)?
    public static func isThisMachine(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let first = UInt32(bigEndian: v4.s_addr) >> 24
            return first == 127 || v4.s_addr == 0
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        if b.dropLast().allSatisfy({ $0 == 0 }) && (b.last == 0 || b.last == 1) { return true }          // :: and ::1
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return b[12] == 127 || b[12...15].allSatisfy { $0 == 0 } }  // ::ffff:127.x.x.x
        return false
    }

    /// `checkURL`, plus where the address really goes: the app's browser-control port is refused however the host is spelled or named
    /// (127.1, 0x7f000001, a decimal number, [::1], ::ffff:127.0.0.1, or a name that points at this machine). Only an address with that
    /// port is looked up. A name that doesn't resolve is let through (it can't load anyway).
    public static func checkURLResolved(_ raw: String, unrestricted: Bool = false,
                                        resolve: @escaping @Sendable (String) -> [String] = WebPaneService.resolveAddresses) async -> (url: URL?, problem: String?) {
        let first = checkURL(raw, unrestricted: unrestricted)
        guard let url = first.url else { return first }
        guard url.port == SharedBrowser.defaultPort, let host = url.host else { return first }
        var addresses: [String] = []
        if let numeric = browserIPv4(host) { addresses.append(numeric) }
        addresses += await withCheckedContinuation { (k: CheckedContinuation<[String], Never>) in
            DispatchQueue.global().async { k.resume(returning: resolve(host)) }
        }
        if addresses.contains(where: isThisMachine) { return (nil, "That address is the app's own browser-control port, which bots can't open.") }
        return first
    }

    static func validRef(_ s: String?) -> String? {
        guard let s, s.count <= 8, s.first == "e", s.dropFirst().allSatisfy(\.isNumber), s.count > 1 else { return nil }
        return s
    }

    private func extended(_ r: WebPaneRequest, tab: String, owner: BrowserOwner) async throws -> WebPaneResponse {
        var opts = r.opts ?? [:]
        if let ref = r.ref { opts["ref"] = ref }
        if let text = r.text { opts["text"] = text }
        if let submit = r.submit { opts["submit"] = submit ? "true" : "false" }
        func need(_ k: String, _ hint: String) -> WebPaneResponse? { (opts[k] ?? "").isEmpty ? .init(ok: false, text: hint) : nil }
        switch r.action {
        case "evaluate":
            if let e = need("script", "Give `script`: JavaScript to run in the page. Use `return` to send a value back.") { return e }
            guard (opts["script"] ?? "").count <= Self.maxScriptCharacters else { return .init(ok: false, text: "Keep `script` under \(Self.maxScriptCharacters) characters.") }
        case "press": if let e = need("key", "Give `key`, like Enter, Tab, Escape, ArrowDown or Control+a.") { return e }
        case "hover":
            guard Self.validRef(opts["ref"]) != nil else { return .init(ok: false, text: "Give a ref from `read`, like e12.") }
        case "select":
            guard Self.validRef(opts["ref"]) != nil else { return .init(ok: false, text: "Give a ref from `read`, like e12.") }
            if let e = need("text", "Give `text`: the option to choose.") { return e }
        case "upload":
            guard Self.validRef(opts["ref"]) != nil else { return .init(ok: false, text: "Give the ref of the file input or its button, from `read`.") }
            guard let path = opts["path"], !path.isEmpty else { return .init(ok: false, text: "Give `path`: the full path of the file.") }
            if let problem = Self.checkUploadPath(path, unrestricted: unrestricted()) { return .init(ok: false, text: problem) }
        case "scroll":
            if let ref = opts["ref"], !ref.isEmpty, Self.validRef(ref) == nil { return .init(ok: false, text: "That ref isn't valid. Use one from `read`, like e12.") }
        case "wait":
            if (opts["text"] ?? "").isEmpty && (opts["selector"] ?? "").isEmpty { return .init(ok: false, text: "Give `text` or `selector` to wait for.") }
        case "dialog":
            guard ["accept", "dismiss"].contains((opts["kind"] ?? "").lowercased()) else { return .init(ok: false, text: "Give `kind`: accept or dismiss (with `text` to answer a prompt).") }
        case "download":
            if let u = opts["url"], !u.isEmpty { if let problem = await Self.checkURLResolved(u, unrestricted: unrestricted()).problem { return .init(ok: false, text: problem) } }
            else if Self.validRef(opts["ref"]) == nil { return .init(ok: false, text: "Give `url` to download, or the `ref` of a link or button that starts the download.") }
        default: break
        }
        let res = try await host.perform(tab: tab, action: r.action, opts: opts, owner: owner)
        let i = await host.info(tab: tab)
        broker.update(tab, title: i.title, url: i.url)
        return res
    }

    public func handle(_ r: WebPaneRequest) async -> WebPaneResponse {
        guard let owner = authorize(r) else { return .init(ok: false, text: "The browser isn't available to this run.") }
        if broker.isLocked { return .init(ok: false, text: broker.lockMessage) }
        guard Self.actions.contains(r.action) else { return .init(ok: false, text: "Unknown action. Use one of: \(Self.actions.joined(separator: ", ")).") }

        if r.action == "tabs" {
            var lines: [String] = []
            for t in broker.tabs(of: owner) {
                guard await host.tabExists(t.targetId) else { broker.forget(t.targetId); continue }
                let i = await host.info(tab: t.targetId)
                lines.append("\(t.targetId)\(t.pinned ? " (kept open for the user)" : ""): \(i.title.isEmpty ? "(untitled)" : i.title) — \(i.url)")
            }
            return .init(ok: true, text: lines.isEmpty ? "You have no tabs open. Use `open` with a url." : lines.joined(separator: "\n"))
        }
        if r.action == "open" {
            let (url, problem) = await Self.checkURLResolved(r.url ?? "", unrestricted: unrestricted())
            guard let url else { return .init(ok: false, text: problem ?? "Bad address.") }
            guard broker.tabs(of: owner).count < Self.maxTabsPerOwner else {
                return .init(ok: false, text: "You have \(Self.maxTabsPerOwner) tabs open. Close one first.")
            }
            do {
                let id = try await host.openTab(url: url)
                broker.claim(id, for: owner, title: "", url: url.absoluteString)
                return .init(ok: true, text: "Opened tab \(id). Use `read` to see the page.")
            } catch { return .init(ok: false, text: "Couldn't open it: \(error.localizedDescription)") }
        }

        // Everything else names one of the bot's own tabs.
        guard let tab = r.tab, broker.isOwned(tab, by: owner) else { return .init(ok: false, text: Self.foreignTab) }
        guard await host.tabExists(tab) else { broker.forget(tab); return .init(ok: false, text: Self.foreignTab) }
        do {
            switch r.action {
            case "goto":
                let (url, problem) = await Self.checkURLResolved(r.url ?? "", unrestricted: unrestricted())
                guard let url else { return .init(ok: false, text: problem ?? "Bad address.") }
                try await host.navigate(tab: tab, to: url)
                return .init(ok: true, text: "Went to \(url.absoluteString). Use `read` to see the page.")
            case _ where Self.extended.contains(r.action) || (r.action == "read" && !(r.opts ?? [:]).isEmpty):
                return try await extended(r, tab: tab, owner: owner)
            case "read":
                let text = try await host.readPage(tab: tab)
                let i = await host.info(tab: tab)
                broker.update(tab, title: i.title, url: i.url)
                return .init(ok: true, text: text)
            case "click":
                guard let ref = Self.validRef(r.ref) else { return .init(ok: false, text: "Give a ref from `read`, like e12.") }
                let out = try await host.click(tab: tab, ref: ref)
                return .init(ok: !out.hasPrefix("ERR"), text: out)
            case "type":
                guard let ref = Self.validRef(r.ref) else { return .init(ok: false, text: "Give a ref from `read`, like e12.") }
                let text = r.text ?? ""
                guard text.count <= Self.maxTypedCharacters else { return .init(ok: false, text: "Type at most \(Self.maxTypedCharacters) characters at a time.") }
                let out = try await host.type(tab: tab, ref: ref, text: text, submit: r.submit ?? false)
                return .init(ok: !out.hasPrefix("ERR"), text: out)
            case "screenshot":
                let png = try await host.screenshot(tab: tab)
                return .init(ok: true, text: "Screenshot of tab \(tab).", png: png)
            case "close":
                if broker.isPinned(tab) { return .init(ok: false, text: CDPFilter.pinnedMessage) }
                await host.closeTab(tab)
                broker.forget(tab)
                return .init(ok: true, text: "Closed tab \(tab).")
            default:
                return .init(ok: false, text: "Unknown action.")
            }
        } catch { return .init(ok: false, text: "That didn't work: \(error.localizedDescription)") }
    }
}

/// The folder the `webpane` tool (in the bot's own process) and the app talk through: requests in, responses out, one file each.
/// The app only trusts the token inside a request.
public enum WebPaneIPC {
    static func requestsDir(_ dir: URL) -> URL { dir.appendingPathComponent("requests", isDirectory: true) }
    static func responsesDir(_ dir: URL) -> URL { dir.appendingPathComponent("responses", isDirectory: true) }

    /// The tool's side: write the request, wait for the answer (up to `timeout` seconds), clean up.
    public static func submit(_ request: WebPaneRequest, in dir: URL, timeout: TimeInterval = 90,
                              fileManager fm: FileManager = .default, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                              now: () -> Date = Date.init) -> WebPaneResponse {
        try? fm.createDirectory(at: requestsDir(dir), withIntermediateDirectories: true)
        try? fm.createDirectory(at: responsesDir(dir), withIntermediateDirectories: true)
        let name = request.id + ".json"
        let reqURL = requestsDir(dir).appendingPathComponent(name), resURL = responsesDir(dir).appendingPathComponent(name)
        guard let data = try? JSONCoding.lineEncoder().encode(request), (try? data.write(to: reqURL, options: .atomic)) != nil else {
            return .init(ok: false, text: "Couldn't reach the app's browser.")
        }
        let deadline = now().addingTimeInterval(timeout)
        while now() < deadline {
            if let d = fm.contents(atPath: resURL.path), let res = try? JSONCoding.decoder().decode(WebPaneResponse.self, from: d) {
                try? fm.removeItem(at: resURL); try? fm.removeItem(at: reqURL)
                return res
            }
            sleep(0.2)
        }
        try? fm.removeItem(at: reqURL)
        return .init(ok: false, text: "The app's browser didn't answer in time. Is the built-in browser switched on?")
    }

    /// The app's side: the requests waiting, oldest first. Requests older than `staleAfter` seconds are dropped.
    public static func pending(in dir: URL, staleAfter: TimeInterval = 300, fileManager fm: FileManager = .default,
                               now: Date = Date()) -> [WebPaneRequest] {
        guard let names = try? fm.contentsOfDirectory(atPath: requestsDir(dir).path) else { return [] }
        var out: [(Date, WebPaneRequest)] = []
        for n in names where n.hasSuffix(".json") {
            let url = requestsDir(dir).appendingPathComponent(n)
            let when = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? now
            if now.timeIntervalSince(when) > staleAfter { try? fm.removeItem(at: url); continue }
            if fm.fileExists(atPath: responsesDir(dir).appendingPathComponent(n).path) { continue }
            if let d = fm.contents(atPath: url.path), let r = try? JSONCoding.decoder().decode(WebPaneRequest.self, from: d) { out.append((when, r)) }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }

    public static func respond(to request: WebPaneRequest, with response: WebPaneResponse, in dir: URL, fileManager fm: FileManager = .default) {
        try? fm.createDirectory(at: responsesDir(dir), withIntermediateDirectories: true)
        if let d = try? JSONCoding.lineEncoder().encode(response) {
            try? d.write(to: responsesDir(dir).appendingPathComponent(request.id + ".json"), options: .atomic)
        }
    }
}

/// The `webpane` tool as bots see it.
public enum WebPaneTool {
    public static let name = "webpane"

    public static var schema: [String: Any] {
        let s = "string"
        return [
            "name": name,
            "description": "Use the browser built into Launchpad: your own tabs, which no other bot can see or touch. Actions: tabs (list yours), open (url → new tab), goto (tab, url), read (tab → the page as text; controls come with refs like [e3]; optional selector to read only part of the page, max_refs to cap the controls listed), click (tab, ref), type (tab, ref, text; submit=true presses Enter), select (tab, ref, text = the option), press (tab, key: Enter, Tab, Escape, ArrowDown, Control+a…), scroll (tab, direction up/down/top/bottom, amount in pixels, or ref to scroll to), hover (tab, ref), evaluate (tab, script: JavaScript, use return to get a value), wait (tab, text or selector, timeout in seconds), back / forward / reload (tab), dialog (tab, kind accept or dismiss, text to answer a prompt: for a page's alert, confirm or prompt box), upload (tab, ref of the file input, path), download (tab, url or ref → saved in your workspace/downloads), screenshot (tab), close (tab). Read again after the page changes, because refs go stale. Don't type passwords you were not given; if a sign-in needs the user, say so and leave the tab open.",
            "inputSchema": ["type": "object", "properties": [
                "action": ["type": s, "enum": WebPaneService.actions],
                "tab": ["type": s, "description": "The tab id from open or tabs"],
                "url": ["type": s, "description": "open/goto: an https:// address"],
                "ref": ["type": s, "description": "click/type: a ref from read, like e12"],
                "text": ["type": s, "description": "type: the text"],
                "submit": ["type": "boolean", "description": "type: press Enter afterwards"],
                "selector": ["type": s, "description": "read: a CSS selector to read only that part of the page; wait: an element to wait for"],
                "max_refs": ["type": "integer", "description": "read: list at most this many controls (default 80; 0 = all; saves tokens on big pages)"],
                "script": ["type": s, "description": "evaluate: JavaScript (a function body; use return)"],
                "key": ["type": s, "description": "press: a key, like Enter, Tab, Escape, ArrowDown, Control+a"],
                "direction": ["type": s, "description": "scroll: up, down, top or bottom"],
                "amount": ["type": "integer", "description": "scroll: pixels (default one screen)"],
                "path": ["type": s, "description": "upload: the full path of the file"],
                "kind": ["type": s, "description": "dialog: accept or dismiss"],
                "timeout": ["type": "integer", "description": "wait/download: seconds to wait (default 10, at most 60)"],
            ] as [String: Any], "required": ["action"]] as [String: Any],
        ]
    }

    /// MCP content items and whether it's an error. Runs in the bot's own tool process.
    public static func call(_ args: [String: Any], dir: URL, token: String, timeout: TimeInterval = 90,
                            sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> (content: [[String: Any]], isError: Bool) {
        func str(_ k: String) -> String? { (args[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var opts: [String: String] = [:]
        for k in ["selector", "script", "key", "direction", "path", "kind"] { if let v = str(k) { opts[k] = v } }
        for k in ["max_refs", "amount", "timeout"] {
            if let n = args[k] as? Int { opts[k] = String(n) } else if let d = args[k] as? Double { opts[k] = String(Int(d)) } else if let v = str(k) { opts[k] = v }
        }
        let req = WebPaneRequest(token: token, action: (args["action"] as? String ?? "").lowercased(), tab: str("tab"), url: str("url"),
                                 ref: str("ref"), text: args["text"] as? String, submit: args["submit"] as? Bool,
                                 pid: ProcessInfo.processInfo.processIdentifier, opts: opts.isEmpty ? nil : opts)
        let res = WebPaneIPC.submit(req, in: dir, timeout: timeout, sleep: sleep)
        var content: [[String: Any]] = [["type": "text", "text": res.text]]
        if let png = res.png { content.append(["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"]) }
        return (content, !res.ok)
    }
}
