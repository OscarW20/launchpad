import Foundation

/// Who a browser tab belongs to: a bot, in one group or project (so the same bot on two projects has two tab sets).
public struct BrowserOwner: Hashable, Codable, Sendable, Identifiable {
    public var botId: String
    /// A group or project id; empty for a one-to-one chat.
    public var scope: String
    public init(botId: String, scope: String = "") { self.botId = botId; self.scope = scope }
    public var id: String { scope.isEmpty ? botId : botId + "@" + scope }
}

/// A tab the app knows about.
public struct BrowserTab: Codable, Hashable, Sendable, Identifiable {
    public var targetId: String
    public var owner: BrowserOwner
    public var title: String
    public var url: String
    public var openedAt: Date
    /// Kept open for the user (a sign-in may be open in it): a bot can't close it, only the user can (Close or Release in the panel).
    public var pinned: Bool = false
    public var id: String { targetId }

    public init(targetId: String, owner: BrowserOwner, title: String, url: String, openedAt: Date, pinned: Bool = false) {
        self.targetId = targetId; self.owner = owner; self.title = title; self.url = url; self.openedAt = openedAt; self.pinned = pinned
    }

    enum CodingKeys: String, CodingKey { case targetId, owner, title, url, openedAt, pinned }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        targetId = try c.decode(String.self, forKey: .targetId)
        owner = try c.decode(BrowserOwner.self, forKey: .owner)
        title = try c.decode(String.self, forKey: .title)
        url = try c.decode(String.self, forKey: .url)
        openedAt = try c.decode(Date.self, forKey: .openedAt)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false     // ledgers saved before pinning
    }
}

/// Which bot owns which tab in the app's Chrome, and whether you've locked the browser while you sign in.
///
/// The proxy (`CDPFilter`) asks this on every message, so a bot can only list, attach to, drive and close tabs it owns. Tabs belong
/// to their owner across runs until closed or released, and are saved so an app restart picks them up again (`reconcile` then drops
/// the ones Chrome no longer has). Tokens are what a run connects with, so a bot can't claim another owner's name: they are
/// handed out by the app per run and only kept in memory.
public final class BrowserBroker: @unchecked Sendable {
    private let lock = NSLock()
    private var byTarget: [String: BrowserTab] = [:]
    private var tokens: [String: BrowserOwner] = [:]
    private var roots: [String: Int32] = [:]
    private var locked = false
    private var shared = false
    private var lockedReason = ""
    private let file: URL?
    private let now: () -> Date

    /// `file`: where tab ownership is saved (in Launchpad's protected data folder); nil keeps it in memory only.
    public init(file: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.file = file
        self.now = now
        if let file, let data = try? Data(contentsOf: file),
           let tabs = try? JSONCoding.decoder().decode([BrowserTab].self, from: data) {
            byTarget = Dictionary(tabs.map { ($0.targetId, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    // MARK: Tokens

    /// A fresh secret for one run of `owner` to connect with (the path of its proxy address). Unguessable; never saved.
    public func issueToken(for owner: BrowserOwner) -> String {
        let token = (0..<4).map { _ in String(UInt64.random(in: 0...UInt64.max), radix: 36) }.joined()
        lock.lock(); tokens[token] = owner; lock.unlock()
        return token
    }

    public func owner(forToken token: String) -> BrowserOwner? {
        lock.lock(); defer { lock.unlock() }
        return tokens[token]
    }

    /// A run ended: its token stops working. Its tabs stay.
    public func revoke(token: String) {
        lock.lock(); tokens[token] = nil; roots[token] = nil; lock.unlock()
    }

    /// Ties a token to the run's engine process, once it has started. The token is in the browser server's command line, which
    /// another process of the same user might read; with this, a copied token only works from inside that run's own process tree.
    public func bind(token: String, rootPid: Int32) {
        lock.lock(); if tokens[token] != nil { roots[token] = rootPid }; lock.unlock()
    }

    /// The result of checking a connection's token and process.
    public enum TokenCheck: Equatable, Sendable {
        case owner(BrowserOwner)
        /// No such token (wrong, or its run ended).
        case unknownToken
        /// The run's process isn't recorded yet (the connection came before the engine's start was noted): retry shortly.
        case notBoundYet
        /// The process at the other end couldn't be identified (an OS lookup failed).
        case peerUnknown(BrowserOwner)
        /// The process is not inside the run's own process tree.
        case outsideRun

        /// A short plain reason for the log. Never includes the token.
        public var reason: String {
            switch self {
            case .owner: return "ok"
            case .unknownToken: return "unknown or ended token"
            case .notBoundYet: return "run process not recorded yet"
            case .peerUnknown: return "connecting process could not be identified"
            case .outsideRun: return "connecting process is not inside the run that was issued this token"
            }
        }
    }

    /// Checks a connection. Only a process that is the bound run's own process or one of its descendants counts as the owner.
    /// `parentOf` returns a process's parent (nil at the top). If the connecting process can't be identified at all (`peerPid` nil)
    /// the result is `peerUnknown`: the caller decides (the token is still valid and bound to a live run).
    public func check(token: String, peerPid: Int32?, parentOf: (Int32) -> Int32?) -> TokenCheck {
        lock.lock()
        let owner = tokens[token], root = roots[token]
        lock.unlock()
        guard let owner else { return .unknownToken }
        guard let root else { return .notBoundYet }
        guard var pid = peerPid else { return .peerUnknown(owner) }
        for _ in 0..<64 {
            if pid == root { return .owner(owner) }
            guard let parent = parentOf(pid), parent > 1, parent != pid else { return .outsideRun }
            pid = parent
        }
        return .outsideRun
    }

    /// Strict form: the owner only if the process is positively inside the run. Fails closed on everything else.
    public func owner(forToken token: String, peerPid: Int32?, parentOf: (Int32) -> Int32?) -> BrowserOwner? {
        if case .owner(let o) = check(token: token, peerPid: peerPid, parentOf: parentOf) { return o }
        return nil
    }

    // MARK: Tabs

    public func tabs() -> [BrowserTab] {
        lock.lock(); defer { lock.unlock() }
        return byTarget.values.sorted { ($0.openedAt, $0.targetId) < ($1.openedAt, $1.targetId) }
    }

    public func tabs(of owner: BrowserOwner) -> [BrowserTab] { tabs().filter { $0.owner == owner } }

    public func owner(ofTab targetId: String) -> BrowserOwner? {
        lock.lock(); defer { lock.unlock() }
        return byTarget[targetId]?.owner
    }

    public func isOwned(_ targetId: String, by owner: BrowserOwner) -> Bool { self.owner(ofTab: targetId) == owner }

    /// A tab was opened for `owner` (or a page it opened opened one). An already-owned tab keeps its first owner.
    @discardableResult
    public func claim(_ targetId: String, for owner: BrowserOwner, title: String = "", url: String = "") -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let existing = byTarget[targetId] { return existing.owner == owner }
        byTarget[targetId] = BrowserTab(targetId: targetId, owner: owner, title: title, url: url, openedAt: now())
        save()
        return true
    }

    /// Chrome reported a new title or address for a tab.
    public func update(_ targetId: String, title: String, url: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var tab = byTarget[targetId], tab.title != title || tab.url != url else { return }
        tab.title = title; tab.url = url
        byTarget[targetId] = tab
        save()
    }

    public func isPinned(_ targetId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return byTarget[targetId]?.pinned ?? false
    }

    /// Keep a tab open for the user (or let bots close it again).
    public func setPinned(_ targetId: String, _ pinned: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard var tab = byTarget[targetId], tab.pinned != pinned else { return }
        tab.pinned = pinned
        byTarget[targetId] = tab
        save()
    }

    /// Pins every tab open now (the user is about to sign in somewhere).
    public func pinAll() {
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for (id, var tab) in byTarget where !tab.pinned { tab.pinned = true; byTarget[id] = tab; changed = true }
        if changed { save() }
    }

    /// The tab is gone (closed), or you released it so nobody owns it any more (it stays open in Chrome, hidden from every bot).
    public func forget(_ targetId: String) {
        lock.lock()
        defer { lock.unlock() }
        if byTarget.removeValue(forKey: targetId) != nil { save() }
    }

    /// Drops tabs Chrome no longer has (after a Chrome or app restart). Returns what was dropped.
    @discardableResult
    public func reconcile(liveTargets: Set<String>) -> [BrowserTab] {
        lock.lock()
        defer { lock.unlock() }
        let gone = byTarget.values.filter { !liveTargets.contains($0.targetId) }
        guard !gone.isEmpty else { return [] }
        for t in gone { byTarget[t.targetId] = nil }
        save()
        return gone.sorted { $0.targetId < $1.targetId }
    }

    // MARK: Shared tabs

    /// On: every bot can see and use every tab in the app's Chrome (list, switch, read, type, close, copy between them), including tabs you
    /// opened yourself. Off: a bot only sees and drives tabs it opened. Either way: bots can't close Chrome, can't wipe sign-ins, can't close a
    /// pinned tab, and the sign-in lock applies. Changes take effect on the next message of every connection.
    public var sharedTabs: Bool {
        get { lock.lock(); defer { lock.unlock() }; return shared }
        set { lock.lock(); shared = newValue; lock.unlock() }
    }

    // MARK: Sign-in lock

    /// You're signing in: bot calls are refused with a plain message until you unlock.
    public func lockBrowser(reason: String = "You're signing in, so the browser is locked.") {
        lock.lock(); locked = true; lockedReason = reason; lock.unlock()
    }
    public func unlockBrowser() { lock.lock(); locked = false; lock.unlock() }
    public var isLocked: Bool { lock.lock(); defer { lock.unlock() }; return locked }
    public var lockMessage: String {
        lock.lock(); defer { lock.unlock() }
        return lockedReason + " Try again in a minute, or ask the user to unlock it."
    }

    private func save() {
        guard let file else { return }
        let data = try? JSONCoding.encoder().encode(Array(byTarget.values).sorted { $0.targetId < $1.targetId })
        if let data { try? data.write(to: file, options: .atomic) }
    }
}
