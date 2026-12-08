import Foundation

// Every connected app puts its whole tool list in front of a bot on every turn, used or not. GitHub, Vercel, Playwright and
// Supabase are the big ones, and almost every bot had all four. This gives each standard role only the ones it works with.
// It only ever switches those four off (never on, never anything else), only for the standard roles (a custom bot keeps what it
// has), and it writes down what it removed so it can be put back.

public enum RoleToolDefaults {
    /// The heavy servers this manages. Any other connector (Atlassian, Linear, your own…) is never touched.
    public static let managed: Set<String> = ["github", "vercel", "playwright", "supabase"]

    /// What each standard role keeps, among the four.
    public static let table: [String: Set<String>] = [
        "lead": ["github"],
        "backend": ["github", "supabase"],
        "frontend": ["github", "vercel", "playwright"],
        "tester": ["github", "playwright"],
        "designer": ["playwright"],
        "shipper": ["github", "vercel"],
        "reviewer": ["github"],
        "planner": [],
        "chief-of-staff": [],
    ]

    /// The standard role a bot id belongs to: `backend`, `backend-2` and `backend-2-2` are all "backend". Nil for anything else.
    public static func role(ofBotId id: String) -> String? {
        var stem = id.lowercased()
        while let dash = stem.lastIndex(of: "-"), !stem[stem.index(after: dash)...].isEmpty,
              stem[stem.index(after: dash)...].allSatisfy(\.isNumber) {
            stem = String(stem[..<dash])
        }
        return table[stem] != nil ? stem : nil
    }

    public static func defaults(forBotId id: String) -> Set<String>? { role(ofBotId: id).flatMap { table[$0] } }

    public struct Change: Codable, Equatable, Sendable {
        public var botId: String
        /// The connector ids taken off, in the order the bot had them.
        public var removed: [String]
    }

    /// What would change: for each standard-role bot, the managed servers it has that its role doesn't keep.
    public static func plan(for bots: [Bot]) -> [Change] {
        bots.compactMap { bot in
            guard let keep = defaults(forBotId: bot.id) else { return nil }
            let removed = bot.connectors.filter { managed.contains($0) && !keep.contains($0) }
            return removed.isEmpty ? nil : Change(botId: bot.id, removed: removed)
        }.sorted { $0.botId < $1.botId }
    }

    /// A short note on what a server adds to every turn, for the bot settings list. Counts are rough (tool counts, not tokens).
    public static func weightNote(for connectorId: String) -> String? {
        switch connectorId {
        case "vercel": return "Very heavy: over 200 tools listed on every turn."
        case "github": return "Heavy: about 40 tools listed on every turn."
        case "supabase": return "Medium: about 30 tools listed on every turn."
        case "playwright": return "Medium: about 20 browser tools listed on every turn."
        default: return nil
        }
    }
}

/// What the one-time change did, kept in Launchpad's data folder (bots can't write it) so it can be undone.
public struct RoleToolDefaultsRecord: Codable, Equatable, Sendable {
    public var appliedAt: Date
    public var changes: [RoleToolDefaults.Change]
    public var undoneAt: Date?

    public var botCount: Int { changes.count }
    public var isUndone: Bool { undoneAt != nil }
}

public struct RoleToolDefaultsStore {
    public let paths: LaunchpadPaths
    let bots: BotStore
    public let file: URL

    public init(paths: LaunchpadPaths) {
        self.paths = paths
        self.bots = BotStore(paths: paths)
        self.file = paths.launchpadData.appendingPathComponent("role-tool-defaults.json")
    }

    public func record() -> RoleToolDefaultsRecord? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONCoding.decoder().decode(RoleToolDefaultsRecord.self, from: data)
    }

    /// True once it has been applied (even if it was undone: an undo sticks, it isn't redone behind your back).
    public var hasRun: Bool { record() != nil }

    private func write(_ r: RoleToolDefaultsRecord) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encoder().encode(r).write(to: file, options: .atomic)
    }

    /// Applies the defaults to the bots that exist now, once. Nothing happens if it has run before (or if no bot would change,
    /// in which case nothing is recorded and a later run can still do it). Returns what changed.
    @discardableResult
    public func applyOnce(now: Date = Date()) throws -> [RoleToolDefaults.Change] {
        guard !hasRun else { return [] }
        return try apply(now: now)
    }

    /// Applies them again after an undo (Settings › "Apply role defaults").
    @discardableResult
    public func apply(now: Date = Date()) throws -> [RoleToolDefaults.Change] {
        let all = bots.loadAll()
        let changes = RoleToolDefaults.plan(for: all)
        guard !changes.isEmpty else { return [] }
        // Write the record first: if saving a bot fails half way, what was removed is still known.
        try write(RoleToolDefaultsRecord(appliedAt: now, changes: changes, undoneAt: nil))
        for change in changes {
            guard var bot = all.first(where: { $0.id == change.botId }) else { continue }
            bot.connectors.removeAll { change.removed.contains($0) }
            try bots.save(bot)
        }
        return changes
    }

    /// Puts back what was taken off, for the bots that still exist and don't already have it. Returns how many bots got something back.
    @discardableResult
    public func undo(now: Date = Date()) throws -> Int {
        guard var r = record(), !r.isUndone else { return 0 }
        var restored = 0
        for change in r.changes {
            guard var bot = try? bots.load(id: change.botId) else { continue }
            let missing = change.removed.filter { !bot.connectors.contains($0) }
            guard !missing.isEmpty else { continue }
            bot.connectors += missing
            try bots.save(bot)
            restored += 1
        }
        r.undoneAt = now
        try write(r)
        return restored
    }
}
