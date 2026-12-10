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
    public var id: String { targetId }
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
    private var locked = false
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
        lock.lock(); tokens[token] = nil; lock.unlock()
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
