#if os(macOS)
import SwiftUI
import LaunchpadCore

/// "Yes, enable it": a bot asks for a setting with a card in the chat and your tap applies it. Only this file's applier writes settings;
/// the bot's tool just posts the card. Core (`SettingsRegistry`) says what can be asked and how it reads.

/// What the app has right now, for checking a request.
struct AppSettingsCatalog: SettingsCatalog {
    let bots: [Bot]
    let groups: [BotGroup]
    let connectors: [(id: String, name: String)]
    let skills: [(id: String, name: String)]

    @MainActor init(_ model: AppModel) {
        bots = model.bots
        groups = model.groups
        connectors = model.connectors.map { ($0.id, $0.name) }
        skills = model.skills.map { ($0.id, $0.name) }
    }
}

/// Writes a change into the app's own stores, so it holds from the bot's next run.
struct AppSettingsApplier: SettingsApplier {
    let model: AppModel

    func current(_ s: ResolvedSetting) -> String { MainActor.assumeIsolated { read(s) } }
    func apply(_ s: ResolvedSetting) throws { try MainActor.assumeIsolated { try write(s) } }

    @MainActor private func read(_ s: ResolvedSetting) -> String {
        let r = s.request
        func word(_ on: Bool) -> String { on ? "on" : "off" }
        switch r.kind {
        case .connector: return word(model.bot(r.target)?.connectors.contains(r.key ?? "") == true)
        case .groupConnector: return word(model.group(r.target)?.connectors.contains(r.key ?? "") == true)
        case .skill: return word(model.bot(r.target)?.skills.contains(r.key ?? "") == true)
        case .permission: return model.bot(r.target)?.permission.rawValue ?? ""
        case .model: return model.bot(r.target)?.model ?? "default"
        case .fullFreedom: return word(model.approvalMode(for: r.target) == .fullFreedom)
        case .appToggle:
            switch r.key {
            case "shared_tabs": return word(SharedBrowserHost.sharedTabs)
            case "unrestricted_browser": return word(WebPaneAccess.unrestricted)
            case "chrome_view": return word(ChromeViewCenter.shared.enabled)
            case "built_in_browser": return word(WebPaneCenter.shared.enabled)
            case "computer_use": return word(model.bot(r.target)?.useComputer == true)
            case "simulator": return word(SimulatorCenter.shared.paneOpen)
            default: return ""
            }
        }
    }

    @MainActor private func write(_ s: ResolvedSetting) throws {
        let r = s.request
        let on = s.value == "on"
        switch r.kind {
        case .connector:
            guard let bot = model.bot(r.target), let key = r.key else { throw SettingError.unknownBot(r.target ?? "") }
            if bot.connectors.contains(key) != on { model.toggle(connector: key, for: bot.id) }
        case .groupConnector:
            guard let group = model.group(r.target), let key = r.key else { throw SettingError.unknownGroup(r.target ?? "") }
            if group.connectors.contains(key) != on { model.toggle(connector: key, forGroup: group.id) }
        case .skill:
            guard let bot = model.bot(r.target), let key = r.key else { throw SettingError.unknownBot(r.target ?? "") }
            if bot.skills.contains(key) != on { model.toggle(skill: key, for: bot.id) }
        case .permission:
            guard var bot = model.bot(r.target), let level = PermissionLevel(rawValue: s.value) else { throw SettingError.unknownBot(r.target ?? "") }
            bot.permission = level
            model.saveBot(bot, instructions: nil)
        case .model:
            guard var bot = model.bot(r.target) else { throw SettingError.unknownBot(r.target ?? "") }
            bot.model = s.value.lowercased() == "default" ? nil : s.value
            model.saveBot(bot, instructions: nil)
        case .fullFreedom:
            guard let group = model.group(r.target) else { throw SettingError.unknownGroup(r.target ?? "") }
            model.setApprovalMode(on ? .fullFreedom : .ask, for: group)
        case .appToggle:
            switch r.key {
            case "shared_tabs": SharedBrowserHost.sharedTabs = on
            case "unrestricted_browser": WebPaneAccess.unrestricted = on
            case "chrome_view": ChromeViewCenter.shared.enabled = on
            case "built_in_browser": WebPaneCenter.shared.enabled = on
            case "computer_use":
                guard var bot = model.bot(r.target) else { throw SettingError.missing("which bot") }
                bot.useComputer = on
                model.saveBot(bot, instructions: nil)
            case "simulator": SimulatorCenter.shared.paneOpen = on
            default: throw SettingError.unknownSetting(r.key ?? "")
            }
        }
    }
}

extension AppModel {
    private func settingsCard(_ messageId: String, in chatId: String) -> (card: SettingCard, liveIndex: Int?)? {
        let i = live[chatId]?.firstIndex { $0.builder.message.id == messageId }
        if let i, let card = live[chatId]?[i].extras.settings { return (card, i) }
        if let card = message(messageId, in: chatId)?.settings { return (card, nil) }
        return nil
    }

    private func store(_ card: SettingCard, liveIndex: Int?, messageId: String, chatId: String) {
        if let liveIndex {
            live[chatId]?[liveIndex].extras.settings = card
        } else {
            changeMessage(messageId, in: chatId) { m in var out = m; out.settings = card; return out }
        }
    }

    /// You tapped Enable (or No) on a bot's settings card. Enable applies each change (remembering what it was, for Undo),
    /// says so in the chat, then tells the bot the way a question's answer does.
    func answerSettings(_ messageId: String, in chatId: String, enable: Bool) {
        guard let (card, liveIndex) = settingsCard(messageId, in: chatId), card.isPending, let meta = chat(chatId) else { return }
        let catalog = AppSettingsCatalog(self)
        let updated = enable ? SettingsRegistry.enable(card, in: catalog, using: AppSettingsApplier(model: self)) : SettingsRegistry.decline(card)
        store(updated, liveIndex: liveIndex, messageId: messageId, chatId: chatId)
        let asker = liveIndex.flatMap { live[chatId]?[$0].botId } ?? message(messageId, in: chatId)?.botId
        if enable {
            let done = updated.items.filter { $0.state == .enabled }.compactMap { $0.note }
            if !done.isEmpty { append(ChatMessage(role: .notice, text: "Enabled: " + done.joined(separator: "; ")), to: chatId) }
        }
        var prompt = SettingsRegistry.answerText(updated, in: catalog)
        if meta.kind == .group, let asker, !asker.isEmpty { prompt = "@\(asker) " + prompt }
        submit(ChatMessage(role: .user, text: prompt), prompt: prompt, to: chatId)
    }

    /// Undo on an enabled settings card: puts each setting back as it was.
    func undoSettings(_ messageId: String, in chatId: String) {
        guard let (card, liveIndex) = settingsCard(messageId, in: chatId) else { return }
        let updated = SettingsRegistry.undo(card, in: AppSettingsCatalog(self), using: AppSettingsApplier(model: self))
        store(updated, liveIndex: liveIndex, messageId: messageId, chatId: chatId)
        let undone = updated.items.filter { $0.state == .undone }.count
        if undone > 0 { append(ChatMessage(role: .notice, text: "Put back \(undone == 1 ? "the change" : "\(undone) changes") you enabled."), to: chatId) }
    }
}

/// The card: one line per change, with Enable and No.
struct SettingsCardView: View {
    @Environment(AppModel.self) private var model
    let card: SettingCard
    let messageId: String
    let chatId: String

    var body: some View {
        let catalog = AppSettingsCatalog(model)
        VStack(alignment: .leading, spacing: 10) {
            Label(card.items.count == 1 ? "Setting" : "Settings", systemImage: "switch.2")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accentText)
            ForEach(card.items) { item in
                let resolved = Result { try SettingsRegistry.resolve(item.request, in: catalog) }
                VStack(alignment: .leading, spacing: 3) {
                    switch resolved {
                    case .failure(let e):
                        Text((e as? SettingError)?.message ?? e.localizedDescription).foregroundStyle(Theme.warning)
                    case .success(let r):
                        Text(Self.sentence(item, resolved: r, model: model)).font(.body.weight(.medium))
                        if let why = item.request.reason, !why.isEmpty {
                            Text(why).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        }
                        if item.state == .pending, let note = r.note {
                            Text(note).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        }
                    }
                    stateLine(item)
                }
            }
            if card.isPending, canTap(catalog) {
                HStack(spacing: 8) {
                    Button { model.answerSettings(messageId, in: chatId, enable: true) } label: { Label("Enable", systemImage: "checkmark") }
                        .buttonStyle(PillButtonStyle())
                    Button { model.answerSettings(messageId, in: chatId, enable: false) } label: { Text("No") }
                        .buttonStyle(PillButtonStyle())
                }
            } else if card.items.contains(where: { $0.state == .enabled }) {
                Button { model.undoSettings(messageId, in: chatId) } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .buttonStyle(PillButtonStyle())
            }
        }
        .padding(Theme.Space.l)
        .frame(maxWidth: 460, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line))
    }

    /// At least one pending change that can be applied (not just errors).
    private func canTap(_ catalog: SettingsCatalog) -> Bool {
        card.items.contains { $0.state == .pending && (try? SettingsRegistry.resolve($0.request, in: catalog)) != nil }
    }

    /// "Growth Lead wants to turn on Playwright for Marketing Ops", without the ** marks.
    static func sentence(_ item: SettingCard.Item, resolved r: ResolvedSetting, model: AppModel) -> String {
        let plain = r.sentence.replacingOccurrences(of: "**", with: "")
        switch item.state {
        case .pending:
            let freedomSame = r.request.kind == .fullFreedom && (model.approvalMode(for: r.request.target) == .fullFreedom) == (r.value == "on")
            let already = r.alreadyThere || freedomSame
            return already ? "Already done: \(r.done)" : "Wants to \(plain)"
        case .enabled: return "Enabled: \(r.done)"
        case .declined: return "Not changed: \(plain)"
        case .undone: return "Put back: \(plain)"
        case .failed: return "Couldn't \(plain)"
        }
    }

    @ViewBuilder private func stateLine(_ item: SettingCard.Item) -> some View {
        if item.state == .failed, let note = item.note {
            Text(note).font(.system(size: 12)).foregroundStyle(Theme.warning)
        }
    }
}
#endif
