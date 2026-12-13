import Foundation

/// What "Copy Chat" and "Copy from Here Down" put on the clipboard: plain markdown, one entry per message,
/// `Name (time):` then the text. Attachments are written as file names. Pure, so it's tested here.
public enum ChatCopy {
    /// The whole chat, or from `startingAt` (that message and everything after it). Deleted messages and empty
    /// ones (nothing to say, no files) are left out. An unknown id copies nothing.
    public static func markdown(messages: [ChatMessage], startingAt id: String? = nil, name: (ChatMessage) -> String,
                                locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var list = messages
        if let id {
            guard let i = messages.firstIndex(where: { $0.id == id }) else { return "" }
            list = Array(messages[i...])
        }
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.dateStyle = .medium
        f.timeStyle = .short
        var entries: [String] = []
        for m in list where m.deleted != true {
            var body = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let files = m.attachments, !files.isEmpty {
                let names = files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                body += (body.isEmpty ? "" : "\n") + "Attachments: " + names
            }
            guard !body.isEmpty else { continue }
            let when = f.string(from: m.createdAt).replacingOccurrences(of: "\u{202F}", with: " ")
            entries.append("\(name(m)) (\(when)):\n\(body)")
        }
        return entries.joined(separator: "\n\n")
    }
}
