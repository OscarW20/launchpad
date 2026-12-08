#if os(macOS)
import SwiftUI
import LaunchpadCore

/// Model switching from the group's members popover, so you don't have to open each bot's settings.
/// Saves to the same `Bot.model` the bot settings sheet edits; the runner reads it when a reply starts,
/// so a change applies from the bot's next reply.
enum MemberModels {
    /// The Claude models offered in menus (the same list as the bot settings sheet).
    static var claude: [(id: String, title: String)] { ModelPicker.claudeModels }

    /// Short name for a model id: "Opus" for "opus", the id itself for anything else.
    static func shortName(_ id: String) -> String {
        claude.first { $0.id == id }?.title.components(separatedBy: ":").first ?? id
    }

    /// What a bot will run on, as a short label: "Opus", "Default (Sonnet)", "Codex default", "llama3.2".
    static func label(for bot: Bot, appDefault: String) -> String {
        switch bot.engine {
        case .claude:
            if let m = bot.model { return shortName(m) }
            return appDefault.isEmpty ? "Default" : "Default (\(shortName(appDefault)))"
        case .codex:
            return bot.model ?? "Codex default"
        case .local:
            return bot.model ?? "No model"
        }
    }
}

/// A small menu on one member's row: shows the bot's current model and lets you pick another.
struct MemberModelMenu: View {
    @Environment(AppModel.self) private var model
    let bot: Bot
    /// The bot is writing a reply right now, so a change only applies to its next one.
    let busy: Bool

    var body: some View {
        let label = MemberModels.label(for: bot, appDefault: model.botModel)
        VStack(alignment: .trailing, spacing: 2) {
            if bot.engine == .local {
                // A local bot's model is whatever its server has downloaded; change it in bot settings.
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .help("Local models are set in this bot's settings")
            } else {
                Menu {
                    Button(defaultTitle) { set(nil) }
                    if bot.engine == .claude {
                        ForEach(MemberModels.claude, id: \.id) { choice in
                            Button(choice.title) { set(choice.id) }
                        }
                    } else if let custom = bot.model {
                        Button(custom) { set(custom) }
                    }
                } label: {
                    Text(label).font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(bot.engine == .codex
                      ? "Codex models are typed in this bot's settings; here you can switch back to Codex's default"
                      : "Change the model \(bot.name) runs on")
                .accessibilityLabel("\(bot.name)'s model: \(label)")
            }
            if busy {
                Text("after this reply")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondary)
            }
        }
    }

    private var defaultTitle: String {
        guard bot.engine == .claude else { return "Codex's own default" }
        return model.botModel.isEmpty ? "Default (Claude Code's default)" : "Default (\(MemberModels.shortName(model.botModel)), from Settings)"
    }

    private func set(_ id: String?) {
        guard var b = model.bot(bot.id), b.model != id else { return }
        b.model = id
        model.saveBot(b, instructions: nil)
    }
}

/// "Set all to…" at the top of the members popover. Only Claude bots can share a model list, so it lists the
/// Claude models and changes the Claude members; Codex and local members keep theirs (and the title says so).
struct SetAllModelsMenu: View {
    @Environment(AppModel.self) private var model
    let members: [String]

    var body: some View {
        let bots = members.compactMap { model.bot($0) }
        let claude = bots.filter { $0.engine == .claude }
        if !claude.isEmpty {
            let everyone = claude.count == bots.count
            Menu {
                Button(model.botModel.isEmpty ? "Default" : "Default (\(MemberModels.shortName(model.botModel)))") { setAll(claude, nil) }
                ForEach(MemberModels.claude, id: \.id) { choice in
                    Button(choice.title) { setAll(claude, choice.id) }
                }
            } label: {
                Text(everyone ? "Set all to…" : "Set Claude bots to…").font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(everyone ? "Switch every member to one model" : "Switch every Claude member to one model; Codex and local bots keep theirs")
        }
    }

    private func setAll(_ bots: [Bot], _ id: String?) {
        for bot in bots where bot.model != id {
            guard var b = model.bot(bot.id) else { continue }
            b.model = id
            model.saveBot(b, instructions: nil)
        }
    }
}
#endif
