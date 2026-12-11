import Foundation

/// Runs of one bot in one chat go one at a time. A second run of the same bot in the same chat while the first is going would resume the
/// same session at the same moment, which is how Claude Code can answer "done" having done nothing. The second waits its turn here.
public actor RunGate {
    private var held: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init() {}

    public static func key(chatId: String, botId: String) -> String { chatId + "\u{1F}" + botId }

    /// Waits until no other run holds `key`, then holds it. Returns how many runs were ahead of this one (0 = it didn't wait).
    @discardableResult
    public func acquire(_ key: String) async -> Int {
        guard held.contains(key) else { held.insert(key); return 0 }
        let ahead = (waiters[key]?.count ?? 0) + 1
        await withCheckedContinuation { waiters[key, default: []].append($0) }
        return ahead
    }

    /// Lets the next waiting run for `key` go (or frees the key).
    public func release(_ key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            next.resume()          // the key stays held, now by the next run
        } else {
            held.remove(key)
        }
    }

    public func isBusy(_ key: String) -> Bool { held.contains(key) }
}

/// What the app writes to its log (never the chat) about a reply that ended with no text, so it can be diagnosed afterwards.
public struct BlankReplyReport: Equatable, Sendable {
    public var runId: String
    public var chatId: String
    public var botId: String
    /// What started the run: your message, a lead's hand-off, a routine, a retry, a steer…
    public var origin: String
    public var sessionId: String?
    public var resumed: Bool
    public var startedAt: Date
    public var endedAt: Date
    /// Runs of this bot in this chat that were queued ahead of it, 0 if none.
    public var queuedBehind: Int
    /// The engine's final result line, scrubbed and cut.
    public var resultLine: String?

    public init(runId: String, chatId: String, botId: String, origin: String, sessionId: String?, resumed: Bool, startedAt: Date,
                endedAt: Date, queuedBehind: Int, resultLine: String?) {
        self.runId = runId; self.chatId = chatId; self.botId = botId; self.origin = origin; self.sessionId = sessionId
        self.resumed = resumed; self.startedAt = startedAt; self.endedAt = endedAt; self.queuedBehind = queuedBehind
        self.resultLine = resultLine.map(Self.cleaned)
    }

    /// Keys, tokens and bearer strings cut out; long lines cut short.
    static func cleaned(_ line: String) -> String {
        let s = SecretRelayPolicy.scrub(line, values: [])
        return s.count > 1500 ? String(s.prefix(1500)) + "…" : s
    }

    /// One line for the log.
    public var logLine: String {
        let secs = String(format: "%.1f", endedAt.timeIntervalSince(startedAt))
        return "blank reply: bot=\(botId) chat=\(chatId) run=\(runId) origin=\(origin) session=\(sessionId ?? "none") resumed=\(resumed) "
            + "took=\(secs)s queuedBehind=\(queuedBehind) result=\(resultLine ?? "no result line")"
    }
}
