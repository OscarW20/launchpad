import Foundation

// One group of bots handing work, or a question, to another group (`send_to_group`), so you don't carry files between chats.
//
// A bot asks with the tool; the app plans the send (`GroupTransfers.plan`): the group must exist in the same workspace, the loop and daily
// limits must allow it, and the files must be allowed. In a group with Full freedom it goes straight out; otherwise you get a Send / No
// card. Delivering (`deliver`) copies the files into the target group's `workspace/inbox/<source>/`, so its bots can read them without access
// to the other group, and produces the message to post there and the prompt that starts the target's lead like a normal mention.
// The ledger of hops and daily counts lives in Launchpad's data folder, which bots can't write.

/// What really happened to a send, written by the app next to the run's actions file and read by the tool, so the bot is told the truth
/// in the same call: "sent", "held" (waiting for the user's Send) or "refused" (with the reason). Contains no secrets.
public struct GroupSendOutcome: Codable, Equatable, Sendable {
    public var status: String
    public var text: String
    public init(status: String, text: String) { self.status = status; self.text = text }

    public static func file(actionsFile: String, id: String) -> URL { URL(fileURLWithPath: actionsFile + ".send-\(Slug.make(id)).json") }
    public func write(to url: URL) { if let d = try? JSONEncoder().encode(self) { try? d.write(to: url, options: .atomic) } }
    public static func read(_ url: URL, fileManager fm: FileManager = .default) -> GroupSendOutcome? {
        fm.contents(atPath: url.path).flatMap { try? JSONDecoder().decode(GroupSendOutcome.self, from: $0) }
    }
}

/// What a bot asked for with `send_to_group`.
public struct GroupSendRequest: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    /// A group's id or name (with or without the #).
    public var target: String
    public var message: String
    /// Files in the bot's own folders (full paths).
    public var files: [String]
    /// Whether the other group should send its answer back (default yes).
    public var replyExpected: Bool

    public init(id: String = UUID().uuidString.lowercased(), target: String, message: String, files: [String] = [], replyExpected: Bool = true) {
        self.id = id; self.target = target; self.message = message; self.files = files; self.replyExpected = replyExpected
    }
}

/// Where a message came from, kept on the message in the target group so it can show "Growth Lead · #OAS Growth" and link back.
public struct GroupSendOrigin: Codable, Equatable, Hashable, Sendable {
    public var groupId: String
    public var groupName: String
    public var botId: String
    public var botName: String
    /// The chat message in the source group this was sent from (the chip links to it).
    public var messageId: String?
    /// One thread of hand-offs back and forth: hops are counted per thread.
    public var threadId: String
    public var hop: Int
    public var replyExpected: Bool
    /// True on the message that comes back (the answer to a send).
    public var isReply: Bool

    public init(groupId: String, groupName: String, botId: String, botName: String, messageId: String? = nil, threadId: String, hop: Int,
                replyExpected: Bool, isReply: Bool = false) {
        self.groupId = groupId; self.groupName = groupName; self.botId = botId; self.botName = botName; self.messageId = messageId
        self.threadId = threadId; self.hop = hop; self.replyExpected = replyExpected; self.isReply = isReply
    }

    /// "Growth Lead · #OAS Growth"
    public var label: String { "\(botName) · #\(groupName)" }
}

/// The groups a bot can reach, written by the app for the run so the tool can check a name and list the others.
public struct ReachableGroup: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var lead: String?
    public init(id: String, name: String, lead: String? = nil) { self.id = id; self.name = name; self.lead = lead }
}

public enum GroupDirectory {
    /// The groups in the same workspace as `source`, other than `source` itself.
    public static func reachable(from source: String?, groups: [BotGroup], bots: [Bot], workspaceOf: (String) -> String) -> [ReachableGroup] {
        let ws = source.map(workspaceOf)
        return groups.filter { $0.id != source && (ws == nil || workspaceOf($0.id) == ws) }
            .map { g in ReachableGroup(id: g.id, name: g.name, lead: g.lead.flatMap { id in bots.first { $0.id == id }?.name }) }
    }

    public static func write(_ list: [ReachableGroup], to url: URL, fileManager fm: FileManager = .default) {
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: url, options: .atomic) }
    }

    public static func read(_ path: String?) -> [ReachableGroup]? {
        guard let path, let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode([ReachableGroup].self, from: data)
    }

    /// Finds the group a bot named, or says which exist.
    public static func resolve(_ target: String, in list: [ReachableGroup]) -> Result<ReachableGroup, GroupTransferError> {
        var t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.hasPrefix("#") { t.removeFirst() }
        if let g = list.first(where: { $0.id.lowercased() == t }) ?? list.first(where: { $0.name.lowercased() == t }) { return .success(g) }
        return .failure(.noSuchGroup(target, list.map(\.name)))
    }
}

public enum GroupTransferError: Error, Equatable, Sendable {
    case notInAGroup
    case noSuchGroup(String, [String])
    case noLead(String)
    case emptyMessage
    case tooLong
    case tooManyFiles
    case badFile(String, String)
    case hopLimit(Int)
    case dailyLimit(Int, String)

    public var message: String {
        switch self {
        case .notInAGroup: return "send_to_group works from a group chat."
        case .noSuchGroup(let t, let names):
            return "There's no group called \"\(t)\" you can reach." + (names.isEmpty ? " There are no other groups in this workspace." : " Groups you can send to: " + names.map { "#\($0)" }.joined(separator: ", ") + ".")
        case .noLead(let g): return "#\(g) has no lead to pick this up. Ask the user to set one."
        case .emptyMessage: return "Write the message to send."
        case .tooLong: return "Keep the message under \(GroupTransfers.maxMessage) characters and put the detail in a file."
        case .tooManyFiles: return "Send at most \(GroupTransfers.maxFiles) files."
        case .badFile(let f, let why): return "Can't send \((f as NSString).lastPathComponent): \(why)"
        case .hopLimit(let n): return "That's \(n) hand-offs back and forth on this thread with no message from the user. Stopping here: ask the user to say go."
        case .dailyLimit(let n, let pair): return "Already sent \(n) messages between \(pair) today. Ask the user to raise the limit."
        }
    }
}

/// A send whose answer hasn't come back yet.
public struct AwaitingReply: Codable, Equatable, Sendable {
    public var origin: GroupSendOrigin
    public var targetGroupId: String
    public var targetLead: String
    /// When it was delivered: the answer is the lead's last words after this.
    public var sentAt: Date
}

/// The counts that stop a loop: hops per thread (reset when you speak) and messages per pair of groups per day.
public struct GroupTransferLedger: Codable, Equatable, Sendable {
    public var hops: [String: Int] = [:]          // thread id -> hops since you last spoke in either group
    public var threadGroups: [String: [String]] = [:]
    public var days: [String: Int] = [:]          // "yyyy-MM-dd|a|b" -> messages that day
    /// Sends that asked for an answer and haven't had one, by thread. Kept here so an app restart doesn't lose them.
    public var awaiting: [String: AwaitingReply] = [:]

    public init() {}

    static func dayKey(_ a: String, _ b: String, now: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: now) + "|" + [a, b].sorted().joined(separator: "|")
    }
}

public final class GroupTransfers: @unchecked Sendable {
    public static let maxHops = 3
    public static let defaultDailyLimit = 10
    public static let maxMessage = 6000
    public static let maxFiles = 5
    public static let maxFileBytes = 5 * 1024 * 1024

    public struct Delivery: Codable, Equatable, Sendable {
        public var request: GroupSendRequest
        public var origin: GroupSendOrigin
        public var targetGroup: ReachableGroup
        public var targetLead: String
        /// What the card says: "Growth Lead wants to send this to #dev oas".
        public var summary: String
    }

    public enum Plan: Equatable, Sendable {
        case send(Delivery)
        case needsApproval(Delivery)
        case refused(GroupTransferError)
    }

    public struct Delivered: Equatable, Sendable {
        /// The message to post in the target group (role user, with `fromGroup` set).
        public var text: String
        public var origin: GroupSendOrigin
        public var copiedFiles: [String]
        /// What starts the target's lead, like a normal mention.
        public var prompt: String
    }

    private let paths: LaunchpadPaths
    private let ledgerURL: URL
    private let lock = NSLock()
    private let now: () -> Date
    public var dailyLimit: Int

    public init(paths: LaunchpadPaths, dailyLimit: Int = GroupTransfers.defaultDailyLimit, now: @escaping () -> Date = Date.init) {
        self.paths = paths
        self.ledgerURL = paths.launchpadData.appendingPathComponent("group-transfers.json")
        self.dailyLimit = dailyLimit
        self.now = now
    }

    func load() -> GroupTransferLedger {
        guard let d = try? Data(contentsOf: ledgerURL), let l = try? JSONDecoder().decode(GroupTransferLedger.self, from: d) else { return GroupTransferLedger() }
        return l
    }
    func save(_ l: GroupTransferLedger) {
        try? FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(l) { try? d.write(to: ledgerURL, options: .atomic) }
    }

    /// Decides what happens with a bot's request. Nothing is copied or counted until `deliver`.
    /// - Parameters:
    ///   - source: the group the bot is in (nil in a one-to-one chat).
    ///   - reachable: the groups in the same workspace, from `GroupDirectory.reachable`.
    ///   - threadId/hop: the thread this continues (nil for a new one).
    public func plan(_ request: GroupSendRequest, source: BotGroup?, bot: Bot, messageId: String?, reachable: [ReachableGroup], leadOf: (String) -> String?,
                     fullFreedom: Bool, threadId: String? = nil, isReply: Bool = false, ownRoots: [String],
                     fileManager fm: FileManager = .default) -> Plan {
        guard let source else { return .refused(.notInAGroup) }
        let text = request.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .refused(.emptyMessage) }
        guard text.count <= Self.maxMessage else { return .refused(.tooLong) }
        guard request.files.count <= Self.maxFiles else { return .refused(.tooManyFiles) }
        let target: ReachableGroup
        switch GroupDirectory.resolve(request.target, in: reachable) { case .success(let g): target = g; case .failure(let e): return .refused(e) }
        guard let lead = leadOf(target.id) else { return .refused(.noLead(target.name)) }
        for f in request.files {
            if let why = Self.fileProblem(f, roots: ownRoots, fileManager: fm) { return .refused(.badFile(f, why)) }
        }
        let thread = threadId ?? UUID().uuidString.lowercased()
        let ledger = load()
        let hop = (ledger.hops[thread] ?? 0) + 1
        if hop > Self.maxHops { return .refused(.hopLimit(Self.maxHops)) }
        let dayKey = GroupTransferLedger.dayKey(source.id, target.id, now: now())
        let sentToday = ledger.days[dayKey] ?? 0
        if sentToday >= dailyLimit { return .refused(.dailyLimit(sentToday, "#\(source.name) and #\(target.name)")) }
        let origin = GroupSendOrigin(groupId: source.id, groupName: source.name, botId: bot.id, botName: bot.name, messageId: messageId, threadId: thread, hop: hop,
                                 replyExpected: request.replyExpected, isReply: isReply)
        let d = Delivery(request: request, origin: origin, targetGroup: target, targetLead: lead,
                         summary: "\(bot.name) wants to send this to #\(target.name)" + (request.files.isEmpty ? "" : " with \(request.files.count) file\(request.files.count == 1 ? "" : "s")"))
        return fullFreedom ? .send(d) : .needsApproval(d)
    }

    /// A file a bot may send: in one of its own folders, a real file of a sensible size, and nothing that looks like a secret (the same line as uploads).
    static func fileProblem(_ raw: String, roots: [String], fileManager fm: FileManager) -> String? {
        let resolved = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).resolvingSymlinksInPath().path
        let inside = roots.contains { r in let root = URL(fileURLWithPath: r).resolvingSymlinksInPath().path; return resolved == root || resolved.hasPrefix(root + "/") }
        guard inside else { return "it isn't in your own folders." }
        if let why = WebPaneService.checkUploadPath(resolved, unrestricted: false, fileManager: fm) { return why }
        let size = ((try? fm.attributesOfItem(atPath: resolved)[.size]) as? NSNumber)?.intValue ?? 0
        if size > maxFileBytes { return "it's over \(maxFileBytes / 1_048_576) MB." }
        return nil
    }

    /// Copies the files into the target's inbox, counts the hop and the day, and returns what to post and how to start the lead.
    public func deliver(_ d: Delivery, fileManager fm: FileManager = .default) -> Delivered {
        let slug = Slug.make(d.origin.groupName)
        let inbox = paths.groups.appendingPathComponent(d.targetGroup.id, isDirectory: true)
            .appendingPathComponent("workspace/inbox/\(slug)", isDirectory: true)
        var copied: [String] = []
        if !d.request.files.isEmpty { try? fm.createDirectory(at: inbox, withIntermediateDirectories: true) }
        for f in d.request.files {
            let src = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
            var name = src.lastPathComponent
            var dest = inbox.appendingPathComponent(name)
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                name = "\(src.deletingPathExtension().lastPathComponent)-\(n).\(src.pathExtension)"; dest = inbox.appendingPathComponent(name); n += 1
            }
            if (try? fm.copyItem(at: src, to: dest)) != nil { copied.append(dest.path) }
        }
        lock.lock()
        var l = load()
        l.hops[d.origin.threadId] = d.origin.hop
        l.threadGroups[d.origin.threadId] = [d.origin.groupId, d.targetGroup.id]
        l.days[GroupTransferLedger.dayKey(d.origin.groupId, d.targetGroup.id, now: now()), default: 0] += 1
        if d.origin.isReply { l.awaiting[d.origin.threadId] = nil }      // the answer went back: nothing left to wait for
        else if d.origin.replyExpected {
            l.awaiting[d.origin.threadId] = AwaitingReply(origin: d.origin, targetGroupId: d.targetGroup.id, targetLead: d.targetLead, sentAt: now())
        }
        save(l)
        lock.unlock()
        var text = d.request.message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !copied.isEmpty { text += "\n\nFiles are in workspace/inbox/\(slug)/: " + copied.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") }
        let ask = d.origin.replyExpected && !d.origin.isReply
            ? "\nWhen your team has an answer, send it back with send_to_group to #\(d.origin.groupName) (this is hop \(d.origin.hop) of \(Self.maxHops))."
            : ""
        let lead = "@\(d.targetLead) "
        let prompt = lead + "\(d.origin.botName) in #\(d.origin.groupName) sent this to your group:\n\n" + text + ask
        return Delivered(text: lead + text, origin: d.origin, copiedFiles: copied, prompt: prompt)
    }

    /// You spoke in a group: threads that include it start counting hops again.
    public func userSpoke(inGroup groupId: String) {
        lock.lock(); defer { lock.unlock() }
        var l = load()
        var changed = false
        for (thread, groups) in l.threadGroups where groups.contains(groupId) && (l.hops[thread] ?? 0) > 0 { l.hops[thread] = 0; changed = true }
        if changed { save(l) }
    }

    /// Sends waiting for an answer from this group.
    public func awaitingReply(from groupId: String) -> [AwaitingReply] { load().awaiting.values.filter { $0.targetGroupId == groupId }.sorted { $0.sentAt < $1.sentAt } }

    /// Gives up on an answer (the user said so, or it can't be sent).
    public func stopWaiting(thread: String) {
        lock.lock(); defer { lock.unlock() }
        var l = load(); l.awaiting[thread] = nil; save(l)
    }

    /// The answer to a send, from the target lead's final words: what goes back to the group that asked. nil if there's nothing to say.
    public static func answer(for a: AwaitingReply, finalText: String) -> GroupSendRequest? {
        let t = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let body = t.count > maxMessage ? String(t.prefix(maxMessage - 40)) + "\n… (cut: ask for the rest)" : t
        return GroupSendRequest(target: a.origin.groupId, message: body, replyExpected: false)
    }

    /// The day's count between two groups (for showing "3 of 10 today").
    public func sentToday(between a: String, and b: String) -> Int { load().days[GroupTransferLedger.dayKey(a, b, now: now())] ?? 0 }
}

/// Requests waiting for your Send / No, kept on disk (Launchpad's data folder) so an app restart doesn't lose them.
public struct PendingGroupSends: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var delivery: GroupTransfers.Delivery; public var sourceChat: String; public var at: Date
        /// The chat notice that shows its Send / No buttons.
        public var noticeId: String?
        public init(delivery: GroupTransfers.Delivery, sourceChat: String, at: Date, noticeId: String? = nil) {
            self.delivery = delivery; self.sourceChat = sourceChat; self.at = at; self.noticeId = noticeId
        }
    }
    public var entries: [String: Entry] = [:]
    public init() {}

    public static func load(_ url: URL) -> PendingGroupSends {
        guard let d = try? Data(contentsOf: url), let p = try? JSONDecoder().decode(PendingGroupSends.self, from: d) else { return PendingGroupSends() }
        return p
    }
    public func save(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: url, options: .atomic) }
    }
    /// Requests older than a week are dropped.
    public mutating func prune(now: Date = Date()) { entries = entries.filter { now.timeIntervalSince($0.value.at) < 7 * 86_400 } }
}
