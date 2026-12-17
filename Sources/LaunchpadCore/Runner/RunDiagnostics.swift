import Foundation

/// Runs of one bot in one chat go one at a time. A second run of the same bot in the same chat while the first is going would resume the
/// same session at the same moment, which is how Claude Code can answer "done" having done nothing. The second waits its turn here.
public actor RunGate {
    private struct Waiter { let id: Int; let continuation: CheckedContinuation<Void, Error> }
    private var held: Set<String> = []
    private var waiters: [String: [Waiter]] = [:]
    private var nextId = 0

    public init() {}

    public static func key(chatId: String, botId: String) -> String { chatId + "\u{1F}" + botId }

    /// Waits until no other run holds `key`, then holds it. Returns how many runs were ahead of this one (0 = it didn't wait).
    /// If the waiting task is cancelled (you pressed Stop), it leaves the queue and throws instead of waiting for a run that may never end;
    /// it doesn't hold the key then, so it must not call `release`.
    @discardableResult
    public func acquire(_ key: String) async throws -> Int {
        try Task.checkCancellation()
        guard held.contains(key) else { held.insert(key); return 0 }
        let ahead = (waiters[key]?.count ?? 0) + 1
        nextId += 1
        let id = nextId
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                waiters[key, default: []].append(Waiter(id: id, continuation: c))
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, id: id) }
        }
        return ahead
    }

    private func cancelWaiter(key: String, id: Int) {
        guard var queue = waiters[key], let i = queue.firstIndex(where: { $0.id == id }) else { return }
        let w = queue.remove(at: i)
        waiters[key] = queue.isEmpty ? nil : queue
        w.continuation.resume(throwing: CancellationError())
    }

    /// Lets the next waiting run for `key` go (or frees the key).
    public func release(_ key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            next.continuation.resume()          // the key stays held, now by the next run
        } else {
            held.remove(key)
        }
    }

    public func isBusy(_ key: String) -> Bool { held.contains(key) }
    public func waiting(_ key: String) -> Int { waiters[key]?.count ?? 0 }
}

/// What a run that has gone quiet is waiting on, from what the app knows. Pure rules; the app asks every few seconds.
public enum RunWatchdog {
    public static let quietAfter: TimeInterval = 180
    public static let stopAfter: TimeInterval = 600
    /// A step that is running (a build, a test suite) is allowed much longer before the run counts as stuck.
    public static let stopAfterWhileStepRuns: TimeInterval = 1800

    public enum Verdict: Equatable, Sendable {
        case fine
        /// Quiet for a while: say what it's waiting on, with Stop.
        case quiet(String)
        /// Quiet too long: end it with this reason.
        case stop(String)
    }

    public struct Facts: Sendable {
        public var secondsSinceLastEvent: TimeInterval
        public var hasStarted: Bool            // any step or text yet
        public var approvalPending: Bool       // a card is waiting for you
        public var toolRunning: String?        // title of the step in progress, if any
        public init(secondsSinceLastEvent: TimeInterval, hasStarted: Bool, approvalPending: Bool, toolRunning: String? = nil) {
            self.secondsSinceLastEvent = secondsSinceLastEvent; self.hasStarted = hasStarted; self.approvalPending = approvalPending; self.toolRunning = toolRunning
        }
    }

    public static func judge(_ f: Facts) -> Verdict {
        // Waiting for you is not silence, and is never cut off.
        if f.approvalPending { return .fine }
        let t = f.secondsSinceLastEvent
        guard t >= quietAfter else { return .fine }
        let mins = Int(t / 60)
        let what: String
        if let tool = f.toolRunning { what = "still running a step (\(tool))" }
        else if !f.hasStarted { what = "its tools or the engine haven't started: nothing has come back" }
        else { what = "the engine has gone quiet between steps" }
        if t >= (f.toolRunning == nil ? stopAfter : stopAfterWhileStepRuns) { return .stop("Nothing came back for \(mins) minutes (\(what)), so Launchpad stopped it. Send the message again.") }
        return .quiet("Quiet for \(mins) min: \(what). You can Stop it.")
    }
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

    /// The same facts as the log line, as a short entry a bot can read (`BlankRunLog`).
    public var markdown: String {
        let f = ISO8601DateFormatter()
        let secs = String(format: "%.1f", endedAt.timeIntervalSince(startedAt))
        return """
        ## \(f.string(from: endedAt)): \(botId)

        - chat: `\(chatId)`, run: `\(runId)`
        - origin: \(origin)
        - session: \(sessionId ?? "none"), resumed: \(resumed ? "yes" : "no")
        - took: \(secs) s, runs queued ahead: \(queuedBehind)
        - engine result: \(resultLine.map { "`" + $0.replacingOccurrences(of: "`", with: "'").replacingOccurrences(of: "\n", with: " ") + "`" } ?? "no result line")

        """
    }

    /// One line for the log.
    public var logLine: String {
        let secs = String(format: "%.1f", endedAt.timeIntervalSince(startedAt))
        return "blank reply: bot=\(botId) chat=\(chatId) run=\(runId) origin=\(origin) session=\(sessionId ?? "none") resumed=\(resumed) "
            + "took=\(secs)s queuedBehind=\(queuedBehind) result=\(resultLine ?? "no result line")"
    }
}

/// Every blank reply, written where the team's bots can read it (`<group workspace>/diagnostics/blank-runs.md`), so the cause can be
/// worked out without the app's log. Keys and tokens are already cut out of the entries (`BlankReplyReport.cleaned`).
public enum BlankRunLog {
    public static let maxBytes = 120_000
    public static let header = "# Blank replies\n\nOne entry per reply that ended with no text and no steps, newest last. Written by Launchpad; read-only for bots.\n\n"

    public static func file(in workspace: URL) -> URL { workspace.appendingPathComponent("diagnostics/blank-runs.md") }

    /// Adds the entry; when the file passes `maxBytes` the oldest entries are dropped.
    @discardableResult
    public static func append(_ report: BlankReplyReport, workspace: URL, fileManager fm: FileManager = .default) -> URL? {
        let url = file(in: workspace)
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var text = (fm.contents(atPath: url.path).flatMap { String(data: $0, encoding: .utf8) }) ?? header
            text += report.markdown
            if text.utf8.count > maxBytes {
                let entries = text.components(separatedBy: "\n## ").dropFirst()
                var kept = Array(entries)
                while kept.joined().utf8.count > maxBytes / 2, kept.count > 1 { kept.removeFirst() }
                text = header + kept.map { "## " + $0 }.joined(separator: "\n")
            }
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch { return nil }
    }
}
