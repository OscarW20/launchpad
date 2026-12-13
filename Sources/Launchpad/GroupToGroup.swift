#if os(macOS)
import Foundation
import Observation
import LaunchpadCore

/// The app's side of `send_to_group`: plans a bot's request (same workspace, limits, files), then sends it straight away in a group with Full
/// freedom, or holds it for your Send / No. Delivering posts the message in the other group and starts its lead like a normal mention.
@MainActor @Observable
final class GroupToGroup {
    static let shared = GroupToGroup()
    /// Requests waiting for your tap, by id. (The card is the next piece of UI; it calls `sendPendingGroupMessage` / `declinePendingGroupMessage`.)
    private(set) var pending: [String: (delivery: GroupTransfers.Delivery, sourceChat: String)] = [:]

    /// The notice message that shows the Send / No buttons -> its request id.
    private(set) var cardFor: [String: String] = [:]

    private var file: URL?

    /// Held requests are kept on disk, so they (and their buttons) survive an app restart.
    func configure(paths: LaunchpadPaths) {
        guard file == nil else { return }
        let url = paths.launchpadData.appendingPathComponent("group-pending.json")
        file = url
        var stored = PendingGroupSends.load(url)
        stored.prune()
        for (id, e) in stored.entries {
            pending[id] = (e.delivery, e.sourceChat)
            if let n = e.noticeId { cardFor[n] = id }
        }
    }

    private func persist() {
        guard let file else { return }
        var s = PendingGroupSends()
        for (id, p) in pending { s.entries[id] = .init(delivery: p.delivery, sourceChat: p.sourceChat, at: Date(), noticeId: cardFor.first { $0.value == id }?.key) }
        s.save(file)
    }

    func registerPending(_ id: String, _ d: GroupTransfers.Delivery, sourceChat: String, noticeId: String? = nil) {
        pending[id] = (d, sourceChat)
        if let noticeId { cardFor[noticeId] = id }
        persist()
    }
    /// The request still waiting behind this notice, if any.
    func request(forNotice id: String) -> String? { cardFor[id].flatMap { pending[$0] != nil ? $0 : nil } }
    func takePending(_ id: String) -> (GroupTransfers.Delivery, String)? {
        defer { persist() }
        return pending.removeValue(forKey: id).map { ($0.delivery, $0.sourceChat) }
    }
}

extension AppModel {
    var groupTransfers: GroupTransfers { GroupToGroup.shared.configure(paths: paths); return GroupTransfers(paths: paths) }

    /// The groups this bot's group can send to, written for the run so the tool can check a name and list the others.
    func writeReachableGroups(for chat: ChatMeta, runId: String) -> String? {
        guard chat.kind == .group, let source = chat.groupId else { return nil }
        let store = WorkspaceStore(paths: paths)
        let list = GroupDirectory.reachable(from: source, groups: groups, bots: bots, workspaceOf: { store.workspaceId(forGroup: $0) })
        let url = paths.chatActions.appendingPathComponent("\(Slug.make(runId)).groups.json")
        GroupDirectory.write(list, to: url)
        return url.path
    }

    /// A bot asked to send something to another group.
    func handleGroupSend(_ request: GroupSendRequest, chatId: String, botId: String, messageId: String, autoAnswer: Bool = false, outcome: URL? = nil) {
        func tell(_ status: String, _ text: String) { if let outcome { GroupSendOutcome(status: status, text: text).write(to: outcome) } }
        guard let meta = chat(chatId), let bot = bot(botId) else { tell("refused", "The chat isn't available."); return }
        let source = meta.kind == .group ? group(meta.groupId) : nil
        let store = WorkspaceStore(paths: paths)
        let reachable = GroupDirectory.reachable(from: source?.id, groups: groups, bots: bots, workspaceOf: { store.workspaceId(forGroup: $0) })
        // A send to the group that last sent to this one continues that thread (and is its answer).
        var thread: String?
        var isReply = false
        if case .success(let target) = GroupDirectory.resolve(request.target, in: reachable),
           let last = messages(for: chatId).last(where: { $0.fromGroup?.groupId == target.id }), let o = last.fromGroup {
            thread = o.threadId
            isReply = true
        } else if let o = messages(for: chatId).last(where: { $0.fromGroup != nil })?.fromGroup {
            // Passing a request on to a third group continues the same chain, so a ring of groups can't go round more than 3 times.
            thread = o.threadId
        }
        let plan = groupTransfers.plan(request, source: source, bot: bot, messageId: messageId, reachable: reachable,
                                       leadOf: { self.group($0)?.lead }, fullFreedom: autoAnswer || approvalMode(for: source?.id) == .fullFreedom,
                                       threadId: thread, isReply: isReply, ownRoots: ChatImages.sendRoots(for: botId, groupId: source?.id, paths: paths))
        switch plan {
        case .refused(let e):
            append(ChatMessage(role: .notice, text: "\(bot.name) couldn't send that to another group: \(e.message)"), to: chatId)
            tell("refused", e.message)
        case .needsApproval(let d):
            let notice = ChatMessage(role: .notice, text: "\(d.summary): “\(String(d.request.message.prefix(160)))”")
            GroupToGroup.shared.registerPending(request.id, d, sourceChat: chatId, noticeId: notice.id)
            append(notice, to: chatId)
            notifyNeedsYou(ReplyNotice(title: d.summary, body: String(d.request.message.prefix(120)), needsYou: true), chatId: chatId)
            tell("held", "This group asks the user first, so #\(d.targetGroup.name) has not received it.")
        case .send(let d):
            if deliverGroupSend(d, from: chatId) { tell("sent", "It has been posted there and its lead is starting on it.") }
            else { tell("refused", "#\(d.targetGroup.name) has no chat to send to.") }
        }
    }

    /// The group finished its work: the answer to every send it was asked for goes back to the group that asked, in the lead's own last words.
    /// (A send that was approved, or went out under Full freedom, doesn't need a second tap for its answer.) If the lead already answered with
    /// `send_to_group`, nothing is waiting any more.
    func sendBackAnswers(from group: BotGroup, chatId: String) {
        for waiting in groupTransfers.awaitingReply(from: group.id) {
            guard let lead = bot(waiting.targetLead) else { groupTransfers.stopWaiting(thread: waiting.origin.threadId); continue }
            let final = messages(for: chatId).last { $0.role == .bot && $0.botId == lead.id && $0.createdAt >= waiting.sentAt && !$0.text.isEmpty }
            guard let text = final?.text, let request = GroupTransfers.answer(for: waiting, finalText: text) else { continue }
            handleGroupSend(request, chatId: chatId, botId: lead.id, messageId: final?.id ?? "", autoAnswer: true)
        }
    }

    /// You tapped Send on a waiting request.
    func sendPendingGroupMessage(_ id: String) {
        guard let (d, chat) = GroupToGroup.shared.takePending(id) else { return }
        deliverGroupSend(d, from: chat)
    }

    func declinePendingGroupMessage(_ id: String) {
        if let (d, chat) = GroupToGroup.shared.takePending(id) {
            append(ChatMessage(role: .notice, text: "Not sent: \(d.summary)."), to: chat)
        }
    }

    @discardableResult
    private func deliverGroupSend(_ d: GroupTransfers.Delivery, from sourceChat: String) -> Bool {
        guard let target = chats.first(where: { $0.kind == .group && $0.groupId == d.targetGroup.id }) else {
            append(ChatMessage(role: .notice, text: "#\(d.targetGroup.name) has no chat to send to."), to: sourceChat)
            return false
        }
        let out = groupTransfers.deliver(d)
        var message = ChatMessage(role: .user, text: out.text)
        message.fromGroup = out.origin
        submit(message, prompt: out.prompt, to: target.id)
        let files = out.copiedFiles.isEmpty ? "" : " with \(out.copiedFiles.count) file\(out.copiedFiles.count == 1 ? "" : "s")"
        append(ChatMessage(role: .notice, text: "Sent to #\(d.targetGroup.name)\(files). Its lead's team will pick it up."), to: sourceChat)
        return true
    }
}
#endif
