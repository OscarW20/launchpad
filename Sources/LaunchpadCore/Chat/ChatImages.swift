import Foundation

/// A picture a bot put in the chat (`post_image`). `path` is the app's own copy, already resized, so it keeps working if the bot
/// moves or deletes the original.
public struct ChatImage: Codable, Hashable, Sendable {
    public var path: String
    public var caption: String?
    public init(path: String, caption: String? = nil) { self.path = path; self.caption = caption }
}

/// Which pictures a bot may show: a PNG, JPEG, WebP or GIF file inside its own folder (or its group's), not too big, not in a place that
/// holds secrets. Checked by the tool in the bot's process, and again by the app before it copies the file.
public enum ChatImages {
    public static let allowedExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    /// Bigger files are refused; the app shrinks anything over `maxPixels` on its longest side.
    public static let maxBytes = 25 * 1024 * 1024
    public static let maxPixels = 2000
    public static let maxCaption = 300
    /// A card of options with pictures: at most this many.
    public static let maxOptionImages = 6

    static let secretFolders: Set<String> = [".launchpad", ".ssh", ".aws", ".gnupg", ".kube", ".docker", "Keychains", ".config"]

    /// nil if `raw` is fine, otherwise what to tell the bot. `roots` are the folders it may use (its own and its group's).
    public static func problem(with raw: String, roots: [String], fileManager fm: FileManager = .default) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Give the path of an image file." }
        let path = (trimmed as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return "Give the full path of the image, starting with /." }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard allowedExtensions.contains(url.pathExtension.lowercased()) else { return "Only PNG, JPEG, WebP and GIF images can be shown." }
        let allowed = roots.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }.filter { !$0.isEmpty }
        guard allowed.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }) else {
            return "That image is outside your folders. Save it in your workspace or the group's folder first."
        }
        let parts = Set(url.path.split(separator: "/").map(String.init))
        if !parts.isDisjoint(with: secretFolders) { return "That image is in a protected place." }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return "There's no image at that path." }
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int, size > maxBytes {
            return "That image is over \(maxBytes / 1_048_576) MB. Save a smaller version."
        }
        return nil
    }

    /// The folders a bot may show pictures from: its own, and its group's when the chat is a group.
    public static func roots(for botId: String, groupId: String?, paths: LaunchpadPaths) -> [String] {
        var out = [paths.botDir(botId).path]
        if let groupId { out.append(paths.groups.appendingPathComponent(groupId, isDirectory: true).path) }
        return out
    }

    /// Where a file to send to another group may come from: the same folders, and the team's shared folder.
    public static func sendRoots(for botId: String, groupId: String?, paths: LaunchpadPaths) -> [String] {
        roots(for: botId, groupId: groupId, paths: paths) + [paths.shared.path]
    }

    /// The pixel size to save a picture at so its longest side is at most `maxPixels` (never enlarged).
    public static func fittedSize(width: Double, height: Double) -> (width: Double, height: Double) {
        let longest = max(width, height)
        guard longest > Double(maxPixels), longest > 0 else { return (width, height) }
        let scale = Double(maxPixels) / longest
        return ((width * scale).rounded(), (height * scale).rounded())
    }

    public static func cleanCaption(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(maxCaption))
    }
}
