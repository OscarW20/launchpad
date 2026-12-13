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

    func registerPending(_ id: String, _ d: GroupTransfers.Delivery, sourceChat: String, noticeId: String? = nil) {
        pending[id] = (d, sourceChat)
        if let noticeId { cardFor[noticeId] = id }
    }
    /// The request still waiting behind this notice, if any.
    func request(forNotice id: String) -> String? { cardFor[id].flatMap { pending[$0] != nil ? $0 : nil } }
    func takePending(_ id: String) -> (GroupTransfers.Delivery, String)? { pending.removeValue(forKey: id).map { ($0.delivery, $0.sourceChat) } }
}

extension AppModel {
    var groupTransfers: GroupTransfers { GroupTransfers(paths: paths) }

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
    func handleGroupSend(_ request: GroupSendRequest, chatId: String, botId: String, messageId: String) {
        guard let meta = chat(chatId), let bot = bot(botId) else { return }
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
        }
        let plan = groupTransfers.plan(request, source: source, bot: bot, messageId: messageId, reachable: reachable,
                                       leadOf: { self.group($0)?.lead }, fullFreedom: approvalMode(for: source?.id) == .fullFreedom,
                                       threadId: thread, isReply: isReply, ownRoots: ChatImages.roots(for: botId, groupId: source?.id, paths: paths))
        switch plan {
        case .refused(let e):
            append(ChatMessage(role: .notice, text: "\(bot.name) couldn't send that to another group: \(e.message)"), to: chatId)
        case .needsApproval(let d):
            let notice = ChatMessage(role: .notice, text: "\(d.summary): “\(String(d.request.message.prefix(160)))”")
            GroupToGroup.shared.registerPending(request.id, d, sourceChat: chatId, noticeId: notice.id)
            append(notice, to: chatId)
            notifyNeedsYou(ReplyNotice(title: d.summary, body: String(d.request.message.prefix(120)), needsYou: true), chatId: chatId)
        case .send(let d):
            deliverGroupSend(d, from: chatId)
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

    private func deliverGroupSend(_ d: GroupTransfers.Delivery, from sourceChat: String) {
        guard let target = chats.first(where: { $0.kind == .group && $0.groupId == d.targetGroup.id }) else {
            append(ChatMessage(role: .notice, text: "#\(d.targetGroup.name) has no chat to send to."), to: sourceChat)
            return
        }
        let out = groupTransfers.deliver(d)
        var message = ChatMessage(role: .user, text: out.text)
        message.fromGroup = out.origin
        submit(message, prompt: out.prompt, to: target.id)
        let files = out.copiedFiles.isEmpty ? "" : " with \(out.copiedFiles.count) file\(out.copiedFiles.count == 1 ? "" : "s")"
        append(ChatMessage(role: .notice, text: "Sent to #\(d.targetGroup.name)\(files). Its lead's team will pick it up."), to: sourceChat)
    }
}
#endif
