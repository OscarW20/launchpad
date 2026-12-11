#if os(macOS)
import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers
import LaunchpadCore

/// Copies a picture a bot wants to show into the app's own folder, shrunk so its longest side is at most `ChatImages.maxPixels`. The
/// bot's file is checked again here (never trusted because the tool said it was fine) and only the copy is ever shown, so the bot
/// moving or changing its file later changes nothing in the chat.
enum ChatImageStore {
    static func folder(_ paths: LaunchpadPaths) -> URL { paths.launchpadData.appendingPathComponent("chat-images", isDirectory: true) }

    /// The app's copy of `source`, or nil if it isn't allowed or can't be read.
    static func importImage(_ source: String, roots: [String], paths: LaunchpadPaths) -> String? {
        guard ChatImages.problem(with: source, roots: roots) == nil else { return nil }
        let url = URL(fileURLWithPath: (source as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        // Only shrink: asking ImageIO for a thumbnail of a small picture would enlarge it.
        let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (properties?[kCGImagePropertyPixelWidth] as? Double) ?? 0, h = (properties?[kCGImagePropertyPixelHeight] as? Double) ?? 0
        let image: CGImage?
        if max(w, h) > Double(ChatImages.maxPixels) {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: ChatImages.maxPixels]
            image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let image else { return nil }
        let dir = folder(paths)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hasAlpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let jpeg = !hasAlpha
        let target = dir.appendingPathComponent(UUID().uuidString.lowercased()).appendingPathExtension(jpeg ? "jpg" : "png")
        guard let dest = CGImageDestinationCreateWithURL(target as CFURL, (jpeg ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return target.path
    }
}

/// Pictures a bot posted, at a readable size. Click one to open it full size.
struct ChatImagesView: View {
    let images: [ChatImage]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                VStack(alignment: .leading, spacing: 4) {
                    ChatPicture(path: image.path, maxWidth: 440, maxHeight: 360)
                    if let caption = image.caption, !caption.isEmpty {
                        Text(caption).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    }
                }
            }
        }
    }
}

/// One picture, scaled to fit, that opens in the default viewer on click.
struct ChatPicture: View {
    let path: String
    var maxWidth: CGFloat
    var maxHeight: CGFloat

    var body: some View {
        if let image = NSImage(contentsOfFile: path) {
            Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Open full size")
            .accessibilityLabel("Image. Open full size")
        } else {
            Label("Image no longer available", systemImage: "photo")
                .font(.system(size: 12)).foregroundStyle(Theme.secondary)
        }
    }
}
#endif
