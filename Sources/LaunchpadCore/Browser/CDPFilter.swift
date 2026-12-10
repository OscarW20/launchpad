import Foundation

/// The rules one bot's connection to Chrome's DevTools protocol (CDP) goes through, so it only ever sees and drives the tabs it owns.
///
/// A proxy in the app sits between a bot's Playwright and Chrome and feeds every message through this, one filter per connection.
/// It is pure message rewriting (no sockets), so it's tested here with captured CDP messages. `BrowserBroker` holds who owns what.
///
/// What it enforces:
/// - Unless `BrowserBroker.sharedTabs` is on (then every tab is visible and usable), tabs the bot doesn't own never appear (`Target.getTargets`, `targetCreated`, `attachedToTarget`, …) and are detached from
///   its session; attaching to, closing, activating or reading one by id is refused as if it didn't exist.
/// - Anything under a session the bot never attached is refused or dropped.
/// - A tab the bot opens, or a popup an owned tab opens, becomes the bot's.
/// - The bot can't close Chrome or its contexts, change browser-wide permissions, or read every cookie in the profile at once.
/// - Browser-wide events (downloads) only reach the bot that caused them.
/// - While you've locked the browser, every command is refused with a plain message.
/// - A new owner starts with a blank tab of its own (Playwright waits for a first page before it will work).
public struct CDPFilter {
    public struct Output {
        public var toClient: [[String: Any]] = []
        public var toChrome: [[String: Any]] = []
        public init() {}
    }

    public static let foreignTabMessage = "Not found: that tab belongs to another bot."
    /// The refusal with what was asked for (the command and the tab or session id), so a bot, and whoever reads its log, can see which
    /// request it was.
    static func foreign(_ method: String, _ id: String?) -> String {
        foreignTabMessage + " (" + method + (id.map { " " + $0 } ?? "") + ")"
    }
    public static let pinnedMessage = "Not allowed: that tab is kept open for the user (they may be signed in to something there). Leave it open, or ask them to close it."
    public static let refusedMessage = "Not allowed: the browser belongs to Launchpad, and bots can't close it or its windows."

    /// Commands that name a tab and are refused for one the bot doesn't own.
    static let tabCommands: Set<String> = ["Target.attachToTarget", "Target.closeTarget", "Target.activateTarget", "Target.getTargetInfo",
                                           "Target.exposeDevToolsProtocol", "Target.sendMessageToTarget", "Target.autoAttachRelated"]
    /// Commands a bot never gets, because they'd take Chrome or other bots' contexts down.
    static let refused: Set<String> = [
        "Browser.close", "Browser.crash", "Browser.crashGpuProcess", "Target.disposeBrowserContext", "Target.createBrowserContext",
        // They change the whole browser for every bot, or describe the machine.
        "Browser.grantPermissions", "Browser.resetPermissions", "Browser.setPermission", "SystemInfo.getInfo", "SystemInfo.getProcessInfo",
        "SystemInfo.getFeatureState",
        // Every sign-in cookie in the shared profile at once. A page's own cookies (`Network.getCookies` on its session) still work.
        "Network.getAllCookies", "Storage.getCookies", "Storage.setCookies", "Storage.clearCookies",
        // Wiping or rewriting sign-ins and caches for the whole shared profile: one bot would log every bot, and you, out.
        "Network.clearBrowserCookies", "Network.deleteCookies", "Network.setCookie", "Network.setCookies", "Network.clearBrowserCache",
        "Storage.clearDataForOrigin", "Storage.clearDataForStorageKey", "Storage.overrideQuotaForOrigin",
        // Crashing a tab's renderer (a pinned tab would lose what's in it).
        "Page.crash", "Page.crashRenderProcess",
    ]

    public let owner: BrowserOwner
    private let broker: BrowserBroker
    private var pending: [Int: (method: String, targetId: String?)] = [:]
    /// Sessions on the browser itself (`Target.attachToBrowserTarget`, which Playwright uses for `newCDPSession`). Commands on them get
    /// the same rules as the bot's own connection, because they can reach the same tabs.
    private var browserSessions: Set<String> = []
    private var sessions: [String: String] = [:]          // session id -> tab it belongs to (children share their parent's)
    private var internalIds: Set<Int> = []
    private var nextInternal = 900_000
    private var initId: Int?
    private var ready = false
    private var held: [[String: Any]] = []
    private var downloads: Set<String> = []
    /// `Target.createTarget` requests sent and not answered yet, and the new-page events held until the answer says which tab is ours.
    private var createsInFlight = 0
    private var heldEvents: [[String: Any]] = []

    public init(owner: BrowserOwner, broker: BrowserBroker) {
        self.owner = owner
        self.broker = broker
    }

    /// Call once when the bot connects. First asks Chrome which tabs are really there: the saved ledger can list tabs from before
    /// Chrome or the app restarted, and a bot that "has" a tab that no longer exists would wait for a first page that never comes.
    /// Dead ones are dropped; a bot with no live tab gets a blank one (Playwright waits for a first page).
    public mutating func start() -> Output {
        var out = Output()
        let id = takeInternal()
        initId = id
        starting = .listing
        out.toChrome.append(["id": id, "method": "Target.getTargets"])
        return out
    }

    private enum Starting { case listing, creating }
    private var starting: Starting = .listing

    /// The answer to the start-up request (listing, then possibly creating the first tab).
    private mutating func finishStart(_ m: [String: Any]) -> Output {
        var out = Output()
        let result = m["result"] as? [String: Any] ?? [:]
        switch starting {
        case .listing:
            let infos = result["targetInfos"] as? [[String: Any]] ?? []
            let live = Set(infos.filter { $0["type"] as? String == "page" }.compactMap { $0["targetId"] as? String })
            // Only if Chrome answered: a failed answer says nothing about which tabs exist.
            if m["error"] == nil {
                for t in broker.tabs(of: owner) where !live.contains(t.targetId) { broker.forget(t.targetId) }
            }
            // With shared tabs the bot can use any page that's already open, and Playwright gets its first page from those.
            if broker.tabs(of: owner).isEmpty, !(broker.sharedTabs && !live.isEmpty) {
                let id = takeInternal()
                initId = id
                starting = .creating
                out.toChrome.append(["id": id, "method": "Target.createTarget", "params": ["url": "about:blank"]])
                return out
            }
        case .creating:
            if let t = result["targetId"] as? String { broker.claim(t, for: owner) }
        }
        initId = nil
        ready = true
        let queued = held; held = []
        for q in queued {
            let o = fromClient(q)
            out.toClient += o.toClient; out.toChrome += o.toChrome
        }
        let events = heldEvents; heldEvents = []
        for e in events {
            let o = fromChrome(e)
            out.toClient += o.toClient; out.toChrome += o.toChrome
        }
        return out
    }

    // MARK: Bot → Chrome

    public mutating func fromClient(_ m: [String: Any]) -> Output {
        var out = Output()
        let id = m["id"] as? Int
        let method = m["method"] as? String ?? ""
        let sessionId = m["sessionId"] as? String
        func reply(_ text: String) {
            guard let id else { return }
            var r: [String: Any] = ["id": id, "error": ["code": -32000, "message": text]]
            if let sessionId { r["sessionId"] = sessionId }
            out.toClient.append(r)
        }
        if broker.isLocked { reply(broker.lockMessage); return out }
        if !ready { held.append(m); return out }
        if let sessionId, sessions[sessionId] == nil, !browserSessions.contains(sessionId) { reply(Self.foreign(method, sessionId)); return out }
        // A session on another bot's tab, kept from a time when tabs were shared, stops working once they aren't.
        if let sessionId, let tab = sessions[sessionId], !permits(tab) { reply(Self.foreign(method, sessionId)); return out }
        if Self.refused.contains(method) { reply(Self.refusedMessage); return out }
        let params = m["params"] as? [String: Any] ?? [:]
        let targetId = params["targetId"] as? String
        if Self.tabCommands.contains(method), let targetId, !permits(targetId) {
            reply(Self.foreign(method, targetId)); return out
        }
        // A tab kept open for the user can't be closed by a bot, by id or through its own session.
        if method == "Target.closeTarget", let targetId, broker.isPinned(targetId) { reply(Self.pinnedMessage); return out }
        if method == "Page.close", let sessionId, let tab = sessions[sessionId], broker.isPinned(tab) { reply(Self.pinnedMessage); return out }
        // Any command that names a session (detach, sendMessageToTarget, …) must name one of the bot's own.
        if let s = params["sessionId"] as? String, sessions[s] == nil, !browserSessions.contains(s) {
            reply(Self.foreign(method, s)); return out
        }
        if let id { pending[id] = (method, targetId) }
        if method == "Target.createTarget", id != nil { createsInFlight += 1 }
        out.toChrome.append(m)
        return out
    }

    // MARK: Chrome → bot

    public mutating func fromChrome(_ m: [String: Any]) -> Output {
        var out = Output()
        if let id = m["id"] as? Int {
            if internalIds.remove(id) != nil {
                if id == initId { return finishStart(m) }
                return out
            }
            let request = pending.removeValue(forKey: id)
            var m = m
            if let sid = m["sessionId"] as? String, sessions[sid] == nil, !browserSessions.contains(sid) { return out }
            if request?.method == "Target.createTarget" {
                // Chrome announces the new tab before this reply. Claim it now, then let the held announcements through (in Chrome's
                // order, before the reply) or drop the ones that turn out to be someone else's.
                createsInFlight = max(0, createsInFlight - 1)
                if let t = (m["result"] as? [String: Any])?["targetId"] as? String { broker.claim(t, for: owner) }
                let queued = heldEvents; heldEvents = []
                for e in queued {
                    let o = fromChrome(e)
                    out.toClient += o.toClient; out.toChrome += o.toChrome
                }
            }
            if var result = m["result"] as? [String: Any] {
                switch request?.method {
                case "Target.createTarget":
                    break
                case "Target.attachToBrowserTarget":
                    if let s = result["sessionId"] as? String { browserSessions.insert(s) }
                case "Target.attachToTarget":
                    if let s = result["sessionId"] as? String, let t = request?.targetId { sessions[s] = t }
                case "Target.getTargets":
                    if let infos = result["targetInfos"] as? [[String: Any]] {
                        result["targetInfos"] = infos.filter { ($0["targetId"] as? String).map { permits($0) } ?? false }
                        m["result"] = result
                    }
                case "Target.closeTarget":
                    if let t = request?.targetId { broker.forget(t) }
                default: break
                }
            }
            out.toClient.append(m)
            return out
        }

        let method = m["method"] as? String ?? ""
        let params = m["params"] as? [String: Any] ?? [:]
        // An event on a browser session is the browser's own news, handled like the bot's main connection (it still goes out with its
        // session id, since `m` is forwarded as is).
        let onBrowserSession = (m["sessionId"] as? String).map { browserSessions.contains($0) } ?? false
        let parentSession = onBrowserSession ? nil : m["sessionId"] as? String

        switch method {
        case "Target.targetCreated", "Target.targetInfoChanged":
            guard let info = params["targetInfo"] as? [String: Any], let t = info["targetId"] as? String else { return out }
            adoptPopup(info)
            if holdsForCreate(info) { heldEvents.append(m); return out }
            guard permits(t) else { return out }
            broker.update(t, title: info["title"] as? String ?? "", url: info["url"] as? String ?? "")
            out.toClient.append(m)
        case "Target.targetDestroyed":
            guard let t = params["targetId"] as? String, permits(t) else { return out }
            broker.forget(t)
            out.toClient.append(m)
        case "Target.attachedToTarget":
            guard let info = params["targetInfo"] as? [String: Any], let t = info["targetId"] as? String,
                  let s = params["sessionId"] as? String else { return out }
            if let parentSession {
                // A frame or worker of a tab the bot attached: it belongs with its parent.
                guard let tab = sessions[parentSession] else { return out }
                sessions[s] = tab
                out.toClient.append(m)
                return out
            }
            // The session the bot just asked for on the browser itself (Chrome announces it before answering). Only while that request
            // is pending: nothing else is ever given a browser session.
            if info["type"] as? String == "browser", pending.values.contains(where: { $0.method == "Target.attachToBrowserTarget" }) {
                browserSessions.insert(s)
                out.toClient.append(m)
                return out
            }
            adoptPopup(info)
            if holdsForCreate(info) { heldEvents.append(m); return out }
            if permits(t) {
                sessions[s] = t
                out.toClient.append(m)
            } else {
                let id = takeInternal()
                out.toChrome.append(["id": id, "method": "Target.detachFromTarget", "params": ["sessionId": s]])
            }
        case "Target.detachedFromTarget":
            guard let s = params["sessionId"] as? String else { return out }
            if browserSessions.remove(s) != nil { out.toClient.append(m); return out }
            guard sessions.removeValue(forKey: s) != nil else { return out }
            out.toClient.append(m)
        case "Browser.downloadWillBegin":
            // The download's frame id is its tab's target id.
            guard let frame = params["frameId"] as? String, permits(frame) else { return out }
            if let g = params["guid"] as? String { downloads.insert(g) }
            out.toClient.append(m)
        case "Browser.downloadProgress":
            guard let g = params["guid"] as? String, downloads.contains(g) else { return out }
            if let state = params["state"] as? String, state != "inProgress" { downloads.remove(g) }
            out.toClient.append(m)
        default:
            if let parentSession {
                if let tab = sessions[parentSession], permits(tab) { out.toClient.append(m) }
            }
            // Other browser-wide events aren't passed on: they could describe other bots' tabs.
        }
        return out
    }

    /// May this bot see and use this tab: its own, or any tab while tabs are shared.
    private func permits(_ targetId: String) -> Bool { broker.sharedTabs || broker.isOwned(targetId, by: owner) }

    /// A new page nobody owns yet, while this bot has a `createTarget` waiting for its answer: it may be the bot's own tab.
    private func holdsForCreate(_ info: [String: Any]) -> Bool {
        guard !broker.sharedTabs, createsInFlight > 0, info["type"] as? String == "page", let t = info["targetId"] as? String else { return false }
        return broker.owner(ofTab: t) == nil
    }

    /// A page opened by a tab this bot owns (window.open, target=_blank) is this bot's too.
    private func adoptPopup(_ info: [String: Any]) {
        guard let t = info["targetId"] as? String, info["type"] as? String == "page",
              let opener = info["openerId"] as? String, broker.isOwned(opener, by: owner),
              broker.owner(ofTab: t) == nil else { return }
        broker.claim(t, for: owner, title: info["title"] as? String ?? "", url: info["url"] as? String ?? "")
    }

    private mutating func takeInternal() -> Int {
        nextInternal += 1
        internalIds.insert(nextInternal)
        return nextInternal
    }
}
