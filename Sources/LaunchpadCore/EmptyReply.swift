import Foundation

/// A reply that ended with nothing to show: no words, no steps, no cards. It used to be saved and drawn as an empty bubble.
extension ChatMessage {
    /// True when the bubble would be blank.
    public var isBlankReply: Bool {
        role == .bot && deleted != true && status != .streaming
            && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && steps.isEmpty && failure == nil && gif == nil && poll == nil && plan == nil && questions == nil
            && approval == nil && (images ?? []).isEmpty && (liveApprovals ?? []).isEmpty && (todos ?? []).isEmpty && (attachments ?? []).isEmpty
    }

    /// The line shown (and saved) for a blank reply, so it always says what happened.
    public func blankReplyNote(botName: String) -> String {
        switch status {
        case .stopped: return "\(botName) was stopped before writing a reply."
        case .failed: return "\(botName) stopped without writing a reply."
        default: return "\(botName) finished without writing a reply. Ask again, or say what you expected."
        }
    }

    /// Fills a blank finished reply with that line. Returns whether it did.
    @discardableResult public mutating func explainIfBlank(botName: String) -> Bool {
        guard isBlankReply else { return false }
        text = blankReplyNote(botName: botName)
        return true
    }
}
