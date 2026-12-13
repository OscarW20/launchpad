import Foundation

/// Changing a setting from the chat. A bot that needs one changed (an app for itself, a permission, a model, a skill, Full freedom, a
/// browser switch…) asks with the `request_setting` tool. That only posts a card. Nothing changes until you tap Enable, and only the app
/// applies it: the bot can't, even with Full freedom on, because the answer goes through the app's own UI and the tool never touches a
/// setting. This file is the one list of what can be asked for, how a request is checked, and how it reads on the card.

/// One change a bot asks for.
public struct SettingRequest: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// An app (connector) on or off for one bot. `key` = the connector id, `value` = on/off.
        case connector
        /// An app on or off for a whole group.
        case groupConnector = "group_connector"
        /// One bot's permission level. `value` = read-only, edit-workspace or full-access.
        case permission
        /// One bot's model. `value` = a model name, or "default".
        case model
        /// A skill on or off for one bot. `key` = the skill id.
        case skill
        /// Full freedom for a group. `value` = on/off.
        case fullFreedom = "full_freedom"
        /// A switch in Settings (see `SettingsRegistry.appToggles`). `key` = its id, `value` = on/off.
        case appToggle = "app_toggle"
    }

    public var id: String
    public var kind: Kind
    /// A bot id or name (for the bot kinds), a group id or name (for the group kinds).
    public var target: String?
    public var key: String?
    public var value: String
    /// Why, in the bot's words (shown under the line, cut to 200 characters).
    public var reason: String?

    public init(id: String = UUID().uuidString.lowercased(), kind: Kind, target: String? = nil, key: String? = nil, value: String, reason: String? = nil) {
        self.id = id; self.kind = kind; self.target = target; self.key = key; self.value = value
        self.reason = reason.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)) }
    }
}

/// The card in the chat: one or more requests and where each stands.
public struct SettingCard: Codable, Equatable, Hashable, Sendable {
    public enum State: String, Codable, Hashable, Sendable { case pending, enabled, declined, undone, failed }
    public struct Item: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var request: SettingRequest
        public var state: State
        /// What it was before the tap, for Undo.
        public var before: String?
        public var note: String?
        public var id: String { request.id }
        public init(request: SettingRequest, state: State = .pending, before: String? = nil, note: String? = nil) {
            self.request = request; self.state = state; self.before = before; self.note = note
        }
    }
    public var items: [Item]
    public var askedAt: Date
    public init(requests: [SettingRequest], askedAt: Date = Date()) { items = requests.map { Item(request: $0) }; self.askedAt = askedAt }
    public var isPending: Bool { items.contains { $0.state == .pending } }
}

/// What the app knows, so a request can be checked against it. The app implements this over its stores; tests use a fake.
public protocol SettingsCatalog {
    var bots: [Bot] { get }
    var groups: [BotGroup] { get }
    /// Apps that exist (connector id and display name). A bot can't ask for an app that isn't there: adding one needs its sign-in, which is its own flow.
    var connectors: [(id: String, name: String)] { get }
    var skills: [(id: String, name: String)] { get }
}

/// What the app does when you tap Enable. It reads the current value first (for Undo), then writes. Every change takes effect for the bot's next run.
public protocol SettingsApplier {
    func current(_ s: ResolvedSetting) -> String
    func apply(_ s: ResolvedSetting) throws
}

public struct ResolvedSetting: Equatable, Sendable {
    public var request: SettingRequest
    public var bot: Bot?
    public var group: BotGroup?
    /// The new value, normalised ("on", "off", a permission raw value, a model name or "default").
    public var value: String
    /// "turn on **Playwright** for **Marketing Ops**": for the card (the `**` mark names).
    public var sentence: String
    /// The same change, done: "Playwright is on for Marketing Ops".
    public var done: String
    /// True when the bot already has it, so there's nothing to tap.
    public var alreadyThere: Bool
    /// A note for the card, e.g. "takes effect on its next message" or "starts a fresh session".
    public var note: String?
}

public enum SettingError: Error, Equatable, Sendable {
    case unknownBot(String), unknownGroup(String), unknownApp(String), unknownSkill(String), unknownSetting(String)
    case badValue(String), missing(String), secret

    public var message: String {
        switch self {
        case .unknownBot(let s): return "I don't know a bot called \"\(s)\"."
        case .unknownGroup(let s): return "I don't know a group called \"\(s)\"."
        case .unknownApp(let s): return "There's no app called \"\(s)\" set up. Adding an app needs its own sign-in, which is done in Apps."
        case .unknownSkill(let s): return "There's no skill called \"\(s)\"."
        case .unknownSetting(let s): return "\"\(s)\" isn't a setting that can be changed from the chat."
        case .badValue(let s): return s
        case .missing(let s): return "The request is missing \(s)."
        case .secret: return "Keys, tokens and passwords are never set from the chat."
        }
    }
}

public enum SettingsRegistry {
    /// The switches in Settings a bot may ask for. One list: the tool refuses anything else.
    public static let appToggles: [(id: String, title: String, summary: String)] = [
        ("shared_tabs", "Shared browser tabs", "every bot can see and use every tab in Chrome"),
        ("unrestricted_browser", "Unrestricted built-in browser", "bots can open files and upload any file in the built-in browser"),
        ("chrome_view", "Chrome view", "a live view of the bots' Chrome inside Launchpad"),
        ("built_in_browser", "Built-in browser", "a browser inside Launchpad that bots can drive"),
        ("computer_use", "Computer use", "bots can use other Mac apps"),
        ("simulator", "iPhone simulator", "bots can build and test phone apps in the simulator pane"),
    ]

    /// Switches that belong to one bot, so the request must name it as `target`.
    public static let perBotToggles: Set<String> = ["computer_use"]

    static let onWords: Set<String> = ["on", "true", "yes", "enable", "enabled", "1"]
    static let offWords: Set<String> = ["off", "false", "no", "disable", "disabled", "0"]
    static let secretWords = ["token", "secret", "password", "passwd", "api_key", "apikey", "api-key", "credential", "private_key", "bearer"]

    /// What the tool itself can check without the app's catalogs: the kind, that the right fields are there, the value shape, and that no
    /// secret is involved. Names are checked against the catalog by `resolve`.
    public static func shapeError(_ r: SettingRequest) -> SettingError? {
        let blob = [r.target, r.key, r.value].compactMap { $0?.lowercased() }.joined(separator: " ")
        if secretWords.contains(where: { blob.contains($0) }) { return .secret }
        switch r.kind {
        case .connector, .skill:
            if (r.target ?? "").isEmpty { return .missing("which bot") }
            if (r.key ?? "").isEmpty { return .missing(r.kind == .skill ? "which skill" : "which app") }
            if boolean(r.value) == nil { return .badValue("Say \"on\" or \"off\".") }
        case .groupConnector:
            if (r.target ?? "").isEmpty { return .missing("which group") }
            if (r.key ?? "").isEmpty { return .missing("which app") }
            if boolean(r.value) == nil { return .badValue("Say \"on\" or \"off\".") }
        case .fullFreedom:
            if (r.target ?? "").isEmpty { return .missing("which group") }
            if boolean(r.value) == nil { return .badValue("Say \"on\" or \"off\".") }
        case .permission:
            if (r.target ?? "").isEmpty { return .missing("which bot") }
            if PermissionLevel(rawValue: r.value.lowercased()) == nil { return .badValue("Permission must be read-only, edit-workspace or full-access.") }
        case .model:
            if (r.target ?? "").isEmpty { return .missing("which bot") }
            let v = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty || v.count > 80 || v.range(of: #"^[A-Za-z0-9._:/\\-]+$"#, options: .regularExpression) == nil { return .badValue("Give a model name like opus or sonnet, or \"default\".") }
        case .appToggle:
            guard let k = r.key, appToggles.contains(where: { $0.id == k }) else { return .unknownSetting(r.key ?? "") }
            if boolean(r.value) == nil { return .badValue("Say \"on\" or \"off\".") }
            if perBotToggles.contains(k), (r.target ?? "").isEmpty { return .missing("which bot (name it as the target: this switch is per bot)") }
        }
        return nil
    }

    public static func boolean(_ s: String) -> Bool? {
        let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return onWords.contains(v) ? true : offWords.contains(v) ? false : nil
    }

    static func find(bot name: String, in catalog: SettingsCatalog) -> Bot? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return catalog.bots.first { $0.id.lowercased() == n } ?? catalog.bots.first { $0.name.lowercased() == n }
    }
    static func find(group name: String, in catalog: SettingsCatalog) -> BotGroup? {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n.hasPrefix("#") { n.removeFirst() }
        return catalog.groups.first { $0.id.lowercased() == n } ?? catalog.groups.first { $0.name.lowercased() == n }
    }

    /// Checks a request against what the app has and writes it as a line for the card. Throws (with a plain message) for anything it doesn't know.
    public static func resolve(_ r: SettingRequest, in catalog: SettingsCatalog) throws -> ResolvedSetting {
        if let e = shapeError(r) { throw e }
        func app(_ key: String) throws -> (id: String, name: String) {
            let k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let c = catalog.connectors.first(where: { $0.id.lowercased() == k }) ?? catalog.connectors.first(where: { $0.name.lowercased() == k }) else { throw SettingError.unknownApp(key) }
            return c
        }
        switch r.kind {
        case .connector:
            guard let bot = find(bot: r.target ?? "", in: catalog) else { throw SettingError.unknownBot(r.target ?? "") }
            let c = try app(r.key ?? "")
            let on = boolean(r.value)!
            var x = r; x.target = bot.id; x.key = c.id
            return ResolvedSetting(request: x, bot: bot, group: nil, value: on ? "on" : "off",
                                   sentence: "turn \(on ? "on" : "off") **\(c.name)** for **\(bot.name)**", done: "\(c.name) is \(on ? "on" : "off") for \(bot.name)",
                                   alreadyThere: bot.connectors.contains(c.id) == on, note: "\(bot.name) has it from its next message.")
        case .groupConnector:
            guard let g = find(group: r.target ?? "", in: catalog) else { throw SettingError.unknownGroup(r.target ?? "") }
            let c = try app(r.key ?? "")
            let on = boolean(r.value)!
            var x = r; x.target = g.id; x.key = c.id
            return ResolvedSetting(request: x, bot: nil, group: g, value: on ? "on" : "off",
                                   sentence: "turn \(on ? "on" : "off") **\(c.name)** for everyone in **\(g.name)**", done: "\(c.name) is \(on ? "on" : "off") for \(g.name)",
                                   alreadyThere: g.connectors.contains(c.id) == on, note: "Everyone in the group has it from their next message.")
        case .permission:
            guard let bot = find(bot: r.target ?? "", in: catalog) else { throw SettingError.unknownBot(r.target ?? "") }
            let level = PermissionLevel(rawValue: r.value.lowercased())!
            var x = r; x.target = bot.id; x.value = level.rawValue
            return ResolvedSetting(request: x, bot: bot, group: nil, value: level.rawValue,
                                   sentence: "give **\(bot.name)** **\(level.displayName)** permission", done: "\(bot.name) now has \(level.displayName) permission",
                                   alreadyThere: bot.permission == level,
                                   note: level == .fullAccess ? "Full access: it can run any command and edit any file except the protected areas." : nil)
        case .model:
            guard let bot = find(bot: r.target ?? "", in: catalog) else { throw SettingError.unknownBot(r.target ?? "") }
            let v = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let isDefault = v.lowercased() == "default"
            var x = r; x.target = bot.id; x.value = isDefault ? "default" : v
            return ResolvedSetting(request: x, bot: bot, group: nil, value: x.value,
                                   sentence: isDefault ? "put **\(bot.name)** back on its default model" : "switch **\(bot.name)** to the **\(v)** model",
                                   done: isDefault ? "\(bot.name) is on its default model" : "\(bot.name) now uses \(v)",
                                   alreadyThere: (bot.model ?? "default").lowercased() == x.value.lowercased(), note: "Starts a fresh session with the new model.")
        case .skill:
            guard let bot = find(bot: r.target ?? "", in: catalog) else { throw SettingError.unknownBot(r.target ?? "") }
            let k = (r.key ?? "").lowercased()
            guard let s = catalog.skills.first(where: { $0.id.lowercased() == k }) ?? catalog.skills.first(where: { $0.name.lowercased() == k }) else { throw SettingError.unknownSkill(r.key ?? "") }
            let on = boolean(r.value)!
            var x = r; x.target = bot.id; x.key = s.id
            return ResolvedSetting(request: x, bot: bot, group: nil, value: on ? "on" : "off",
                                   sentence: "\(on ? "give" : "take away") the **\(s.name)** skill \(on ? "to" : "from") **\(bot.name)**", done: "\(bot.name) \(on ? "has" : "no longer has") the \(s.name) skill",
                                   alreadyThere: bot.skills.contains(s.id) == on, note: nil)
        case .fullFreedom:
            guard let g = find(group: r.target ?? "", in: catalog) else { throw SettingError.unknownGroup(r.target ?? "") }
            let on = boolean(r.value)!
            var x = r; x.target = g.id
            return ResolvedSetting(request: x, bot: nil, group: g, value: on ? "on" : "off",
                                   sentence: "turn **Full freedom** \(on ? "on" : "off") for **\(g.name)**", done: "Full freedom is \(on ? "on" : "off") for \(g.name)",
                                   alreadyThere: false,   // the app knows the group's mode; it fills this in
                                   note: on ? "Its bots will push, deploy and delete without asking you first. Secrets stay protected." : nil)
        case .appToggle:
            let t = appToggles.first { $0.id == r.key }!
            let on = boolean(r.value)!
            var x = r; x.value = on ? "on" : "off"
            return ResolvedSetting(request: x, bot: nil, group: nil, value: x.value,
                                   sentence: "turn **\(t.title)** \(on ? "on" : "off") (\(t.summary))", done: "\(t.title) is \(on ? "on" : "off")",
                                   alreadyThere: false, note: nil)
        }
    }

    /// You tapped Enable: applies each pending item, remembering what it was. Items that fail say why and the rest still go.
    public static func enable(_ card: SettingCard, in catalog: SettingsCatalog, using applier: SettingsApplier) -> SettingCard {
        var out = card
        for i in out.items.indices where out.items[i].state == .pending {
            do {
                let s = try resolve(out.items[i].request, in: catalog)
                let before = applier.current(s)
                out.items[i].before = before
                if before == s.value {
                    // Nothing to change: say so, rather than claiming a change that never happened.
                    out.items[i].state = .enabled
                    out.items[i].note = "\(s.done) (it already was)"
                    continue
                }
                try applier.apply(s)
                // Read it back: "Enabled" only if the setting really is that now.
                guard applier.current(s) == s.value else {
                    out.items[i].state = .failed
                    out.items[i].note = "Tried to change it, but it didn't take. Open Settings and check it."
                    continue
                }
                out.items[i].state = .enabled
                out.items[i].note = s.done
            } catch let e as SettingError {
                out.items[i].state = .failed; out.items[i].note = e.message
            } catch {
                out.items[i].state = .failed; out.items[i].note = "That didn't work: \(error.localizedDescription)"
            }
        }
        return out
    }

    /// You tapped No.
    public static func decline(_ card: SettingCard) -> SettingCard {
        var out = card
        for i in out.items.indices where out.items[i].state == .pending { out.items[i].state = .declined }
        return out
    }

    /// Undo: puts back what each enabled item was before the tap.
    public static func undo(_ card: SettingCard, in catalog: SettingsCatalog, using applier: SettingsApplier) -> SettingCard {
        var out = card
        for i in out.items.indices where out.items[i].state == .enabled {
            guard let before = out.items[i].before, var s = try? resolve(out.items[i].request, in: catalog) else { continue }
            s.value = before
            s.request.value = before
            do { try applier.apply(s); out.items[i].state = .undone; out.items[i].note = "Put back." } catch { out.items[i].note = "Couldn't put it back." }
        }
        return out
    }

    /// The line the bot hears after you answer, in place of waiting: it arrives as the user's next message, like a question card's answer.
    public static func answerText(_ card: SettingCard, in catalog: SettingsCatalog) -> String {
        let lines = card.items.map { item -> String in
            let name = (try? resolve(item.request, in: catalog).done) ?? "that change"
            switch item.state {
            case .enabled:
                let already = (item.note ?? "").hasSuffix("(it already was)")
                return already ? "It was already set: \(name). If you still can't use it, the cause is somewhere else, so say exactly what's missing." : "Done: \(name)."
            case .declined: return "No: don't change that (\(name))."
            case .failed: return "Couldn't change it: \(item.note ?? "unknown")."
            default: return "Not answered yet."
            }
        }
        return lines.joined(separator: " ")
    }
}
