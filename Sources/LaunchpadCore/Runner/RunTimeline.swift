import Foundation

/// A per-run timeline for the app log: how long each phase before the engine took (waiting its turn, setting up, the browser, the undo
/// snapshot), when the engine started and sent its first event, each step's start and end, and any silence over `gap` seconds. Pure
/// bookkeeping (the caller passes the clock), so the lines can be tested. One line each; never the bot's words, only step titles.
public struct RunTimeline: Sendable {
    public let runId: String
    public let bot: String
    public let gap: TimeInterval
    private let t0: Date
    private var last: Date
    private var openSteps: [String: (title: String, at: Date)] = [:]
    private var sawFirst = false
    public private(set) var lines: [String] = []

    public init(runId: String, bot: String, start: Date = Date(), gap: TimeInterval = 30) {
        self.runId = runId; self.bot = bot; self.gap = gap; self.t0 = start; self.last = start
    }

    private func at(_ now: Date) -> String { String(format: "+%.1fs", now.timeIntervalSince(t0)) }

    private mutating func add(_ now: Date, _ text: String) { lines.append("run \(runId.prefix(8)) \(bot) \(at(now)) \(text)") }

    /// A phase before the engine started, with how long it took.
    @discardableResult
    public mutating func phase(_ name: String, seconds: TimeInterval, now: Date) -> String {
        add(now, "phase \(name) took \(String(format: "%.1f", seconds))s" + (seconds >= gap ? " SLOW" : ""))
        last = now
        return lines[lines.count - 1]
    }

    @discardableResult
    public mutating func spawned(now: Date) -> String { add(now, "engine started"); last = now; return lines[lines.count - 1] }

    /// Any event from the engine. Returns the log lines this added.
    @discardableResult
    public mutating func event(_ kind: Kind, now: Date) -> [String] {
        let before = lines.count
        let quiet = now.timeIntervalSince(last)
        if !sawFirst { sawFirst = true; add(now, "first event after \(String(format: "%.1f", quiet))s" + (quiet >= gap ? " SLOW" : "")) }
        else if quiet >= gap { add(now, "silent for \(Int(quiet))s before this") }
        switch kind {
        case .stepStarted(let id, let title):
            openSteps[id] = (title, now)
            add(now, "step start: \(title)")
        case .stepFinished(let id, let failed):
            if let s = openSteps.removeValue(forKey: id) {
                let d = now.timeIntervalSince(s.at)
                add(now, "step \(failed ? "failed" : "end"): \(s.title) took \(String(format: "%.1f", d))s" + (d >= gap ? " SLOW" : ""))
            }
        case .finished: add(now, "finished")
        case .other: break
        }
        last = now
        return Array(lines[before...])
    }

    /// The steps still open: what a stuck run is probably waiting on.
    public func stillRunning(now: Date) -> [String] {
        openSteps.values.sorted { $0.at < $1.at }.map { "\($0.title) (\(Int(now.timeIntervalSince($0.at)))s)" }
    }

    public enum Kind: Sendable {
        case stepStarted(id: String, title: String)
        case stepFinished(id: String, failed: Bool)
        case finished
        case other
    }
}
