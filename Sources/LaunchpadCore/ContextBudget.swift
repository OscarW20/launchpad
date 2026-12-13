import Foundation

// How much of the team's conversation each bot is sent on a group turn. Tokens are billed for everything a bot reads on every
// turn, and bots passing long messages back and forth is where a team's limit goes. A bot that's handed work needs the
// hand-off, what you last said, anything that names it, and the group's progress file, not the whole chat.

/// Saved in Launchpad's data folder (which bots can't write).
public struct ContextBudget: Codable, Equatable, Sendable {
    public static let defaultMemberMessages = 6
    public static let defaultLeadMessages = 12
    public static let defaultMessageChars = 1500
    public static let defaultSessionTurns = 12

    /// The most messages a worker bot is shown on one turn (what you last wrote, messages naming it and the hand-off always count).
    public var memberMessages: Int
    /// The same for the lead, who needs more of the picture.
    public var leadMessages: Int
    /// A teammate's message is cut to this many characters (long output belongs in a file, with a summary in the chat).
    public var messageChars: Int
    /// After this many turns in one run a bot starts a fresh session and resumes from the group's progress file. 0 never does.
    public var sessionTurns: Int

    public init(memberMessages: Int = ContextBudget.defaultMemberMessages, leadMessages: Int = ContextBudget.defaultLeadMessages,
                messageChars: Int = ContextBudget.defaultMessageChars, sessionTurns: Int = ContextBudget.defaultSessionTurns) {
        self.memberMessages = min(max(memberMessages, 2), 40)
        self.leadMessages = min(max(leadMessages, 2), 40)
        self.messageChars = min(max(messageChars, 300), 20_000)
        self.sessionTurns = sessionTurns <= 0 ? 0 : min(max(sessionTurns, 3), 200)
    }

    enum CodingKeys: String, CodingKey { case memberMessages, leadMessages, messageChars, sessionTurns }

    /// Reads leniently: anything missing or unreadable is the default, and values are clamped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(memberMessages: (try? c.decodeIfPresent(Int.self, forKey: .memberMessages)) ?? Self.defaultMemberMessages,
                  leadMessages: (try? c.decodeIfPresent(Int.self, forKey: .leadMessages)) ?? Self.defaultLeadMessages,
                  messageChars: (try? c.decodeIfPresent(Int.self, forKey: .messageChars)) ?? Self.defaultMessageChars,
                  sessionTurns: (try? c.decodeIfPresent(Int.self, forKey: .sessionTurns)) ?? Self.defaultSessionTurns)
    }

    public func messages(forLead isLead: Bool) -> Int { isLead ? leadMessages : memberMessages }
}

/// `.launchpad/context-budget.json`.
public struct ContextBudgetStore {
    public let file: URL

    public init(paths: LaunchpadPaths) {
        file = paths.launchpadData.appendingPathComponent("context-budget.json")
    }

    public func load() -> ContextBudget {
        guard let data = try? Data(contentsOf: file),
              let budget = try? JSONCoding.decoder().decode(ContextBudget.self, from: data) else { return ContextBudget() }
        return budget
    }

    public func save(_ budget: ContextBudget) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encoder().encode(budget).write(to: file, options: .atomic)
    }
}

/// Picks which messages a bot is shown.
public enum ContextSelection {
    /// `candidates` in order, cut to `limit`: the newest messages, but always the last thing you wrote (not a message another group sent), anything that names
    /// `bot`, and the hand-off (the last message from `handedOnBy`). The rest of the room goes to the newest. Chronological.
    /// `omitted` is how many were left out.
    public static func select(_ candidates: [ChatMessage], for bot: String, handedOnBy: String?, limit: Int,
                              mentions: (ChatMessage) -> [String]) -> (kept: [ChatMessage], omitted: Int) {
        guard candidates.count > limit else { return (candidates, 0) }
        var must = Set<Int>()
        // What YOU last wrote (another group's message is not that), and also the newest request from another group, which is its own task.
        if let i = candidates.lastIndex(where: { $0.role == .user && $0.fromGroup == nil }) { must.insert(i) }
        if let i = candidates.lastIndex(where: { $0.role == .user && $0.fromGroup != nil }) { must.insert(i) }
        for (i, m) in candidates.enumerated() where m.role != .notice && mentions(m).contains(bot) { must.insert(i) }
        if let by = handedOnBy, let i = candidates.lastIndex(where: { $0.role == .bot && $0.botId == by }) { must.insert(i) }
        var chosen = must
        var i = candidates.count - 1
        while chosen.count < limit, i >= 0 {
            chosen.insert(i)
            i -= 1
        }
        // More must-haves than room: keep the newest of them, never fewer than what you wrote last.
        var indices = chosen.sorted()
        if indices.count > max(limit, must.count) { indices = Array(indices.suffix(max(limit, must.count))) }
        return (indices.map { candidates[$0] }, candidates.count - indices.count)
    }
}

/// A warning when a bot's standing instructions are long: they're read on every turn.
public enum InstructionAudit {
    public static let claudeMDLines = 200
    public static let memoryChars = 8000

    public static func warnings(botDir: URL, fileManager fm: FileManager = .default) -> [String] {
        var out: [String] = []
        if let text = try? String(contentsOf: botDir.appendingPathComponent("CLAUDE.md"), encoding: .utf8) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
            if lines > claudeMDLines { out.append("CLAUDE.md is \(lines) lines: it's read on every turn. Keep it under \(claudeMDLines).") }
        }
        if let text = try? String(contentsOf: botDir.appendingPathComponent("MEMORY.md"), encoding: .utf8), text.count > memoryChars {
            out.append("MEMORY.md is \(text.count / 1000)k characters: it's read at the start of every task. Trim it to what still matters.")
        }
        return out
    }
}

/// What a bot is told about the limits it works within, so it can plan around them instead of finding out by running into them.
public enum LimitsNote {
    /// For a bot in a group. Short on purpose: it's in the system prompt on every turn.
    public static func text(budget: ContextBudget, limits: RunLimits, isLead: Bool, handoffPath: String?) -> String {
        let seen = budget.messages(forLead: isLead)
        var lines = ["Limits you work within:"]
        lines.append("- In this group you're sent your \(seen) most recent unseen messages at most, with long ones cut in the middle (the parts that name you are kept) and saved in full, where the cut note says."
                     + (handoffPath.map { " Where things stand is in \($0)." } ?? ""))
        if budget.sessionTurns > 0 {
            lines.append("- After \(budget.sessionTurns) turns in one run your session starts fresh, so put anything you'll need later in a file in the project folder.")
        }
        lines.append("- Something that needs my OK waits about \(Int(GuardHook.waitTimeout / 60)) minutes for my answer, then doesn't run, so say what you wanted and carry on with the rest.")
        lines.append("- A run stops after \(limits.maxHandoffs) hand-offs, or when the same hand-off repeats \(LoopDetector.repeats) times with nothing new.")
        return lines.joined(separator: "\n")
    }
}
