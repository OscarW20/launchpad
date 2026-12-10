import Foundation

/// The messages the Chrome view pane sends so a person can use a Chrome tab through a picture of it: clicks, scrolling and typing
/// as DevTools-protocol `Input.*` calls, plus the screencast start and acknowledgement. Pure, so it's tested here; the app's pane
/// does the sockets.
public enum ChromeViewInput {
    /// DevTools modifier bits: alt 1, control 2, meta (command) 4, shift 8.
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let alt = Modifiers(rawValue: 1)
        public static let control = Modifiers(rawValue: 2)
        public static let meta = Modifiers(rawValue: 4)
        public static let shift = Modifiers(rawValue: 8)
    }

    public enum Button: String, Sendable { case none, left, middle, right }

    /// Where a point in the picture is in the page. The picture is the page scaled to fit, so one factor serves both directions.
    /// Clamped into the page; nil if there's nothing to map to.
    public static func pagePoint(viewPoint: (x: Double, y: Double), imageSize: (width: Double, height: Double),
                                 pageSize: (width: Double, height: Double)) -> (x: Double, y: Double)? {
        guard imageSize.width > 0, imageSize.height > 0, pageSize.width > 0, pageSize.height > 0 else { return nil }
        let x = min(max(viewPoint.x / imageSize.width * pageSize.width, 0), pageSize.width - 1)
        let y = min(max(viewPoint.y / imageSize.height * pageSize.height, 0), pageSize.height - 1)
        return (x, y)
    }

    /// The rectangle the picture occupies inside a view of `container` size when it's scaled to fit and centred.
    public static func fittedRect(image: (width: Double, height: Double), container: (width: Double, height: Double))
        -> (x: Double, y: Double, width: Double, height: Double)? {
        guard image.width > 0, image.height > 0, container.width > 0, container.height > 0 else { return nil }
        let scale = min(container.width / image.width, container.height / image.height)
        let w = image.width * scale, h = image.height * scale
        return ((container.width - w) / 2, (container.height - h) / 2, w, h)
    }

    // MARK: Mouse

    /// `type`: mousePressed, mouseReleased or mouseMoved. `buttons` is the bitmask of buttons held (left 1, right 2, middle 4).
    public static func mouse(type: String, x: Double, y: Double, button: Button = .none, clickCount: Int = 0,
                             buttons: Int = 0, modifiers: Modifiers = []) -> [String: Any] {
        ["method": "Input.dispatchMouseEvent",
         "params": ["type": type, "x": x, "y": y, "button": button.rawValue, "clickCount": clickCount,
                    "buttons": buttons, "modifiers": modifiers.rawValue] as [String: Any]]
    }

    /// Scrolling: deltas in page pixels, positive y scrolls down (the sign flip from a Mac's natural scrolling is the caller's).
    public static func wheel(x: Double, y: Double, deltaX: Double, deltaY: Double, modifiers: Modifiers = []) -> [String: Any] {
        ["method": "Input.dispatchMouseEvent",
         "params": ["type": "mouseWheel", "x": x, "y": y, "deltaX": deltaX, "deltaY": deltaY, "modifiers": modifiers.rawValue] as [String: Any]]
    }

    // MARK: Keys

    /// Keys that aren't typed characters: what Chrome expects for each (`key`, `code`, Windows virtual key code, text).
    static let named: [UInt16: (key: String, code: String, vk: Int, text: String?)] = [
        36: ("Enter", "Enter", 13, "\r"), 76: ("Enter", "NumpadEnter", 13, "\r"), 48: ("Tab", "Tab", 9, nil), 51: ("Backspace", "Backspace", 8, nil),
        117: ("Delete", "Delete", 46, nil), 53: ("Escape", "Escape", 27, nil), 123: ("ArrowLeft", "ArrowLeft", 37, nil),
        124: ("ArrowRight", "ArrowRight", 39, nil), 125: ("ArrowDown", "ArrowDown", 40, nil), 126: ("ArrowUp", "ArrowUp", 38, nil),
        115: ("Home", "Home", 36, nil), 119: ("End", "End", 35, nil), 116: ("PageUp", "PageUp", 33, nil), 121: ("PageDown", "PageDown", 34, nil),
    ]

    /// The key events for one key press on a Mac keyboard: `keyCode` is the Mac's, `characters` what it types (already shifted).
    /// A typed character sends keyDown with its text then keyUp; a named key sends its own name and code. Command shortcuts send no
    /// text (the page would insert it); paste is handled by the pane with `insertText`.
    public static func keyEvents(keyCode: UInt16, characters: String, modifiers: Modifiers = []) -> [[String: Any]] {
        func event(_ type: String, key: String, code: String, vk: Int, text: String?) -> [String: Any] {
            var p: [String: Any] = ["type": type, "key": key, "code": code, "windowsVirtualKeyCode": vk, "nativeVirtualKeyCode": vk,
                                    "modifiers": modifiers.rawValue]
            if let text, type == "keyDown" { p["text"] = text; p["unmodifiedText"] = text }
            return ["method": "Input.dispatchKeyEvent", "params": p]
        }
        if let n = named[keyCode] {
            return [event("keyDown", key: n.key, code: n.code, vk: n.vk, text: modifiers.contains(.meta) ? nil : n.text),
                    event("keyUp", key: n.key, code: n.code, vk: n.vk, text: nil)]
        }
        guard let first = characters.first else { return [] }
        let upper = String(first).uppercased()
        let vk = first.isLetter ? Int(upper.unicodeScalars.first!.value) : Int(first.unicodeScalars.first!.value)
        let code = first.isLetter ? "Key" + upper : first.isNumber ? "Digit" + String(first) : String(first)
        let typed: String? = modifiers.contains(.meta) || modifiers.contains(.control) ? nil : characters
        var down = event("keyDown", key: String(first), code: code, vk: vk, text: typed)
        // Chrome on a Mac runs Command shortcuts (select all, copy, paste…) from `commands`, not from the key itself.
        if modifiers.contains(.meta), let command = editingCommand(for: first, shift: modifiers.contains(.shift)) {
            var p = down["params"] as? [String: Any] ?? [:]
            p["commands"] = [command]
            down["params"] = p
        }
        return [down, event("keyUp", key: String(first), code: code, vk: vk, text: nil)]
    }

    /// The editing command a Command+letter stands for on a Mac.
    static func editingCommand(for key: Character, shift: Bool) -> String? {
        switch key.lowercased() {
        case "a": return "selectAll"
        case "c": return "copy"
        case "x": return "cut"
        case "v": return shift ? "pasteAndMatchStyle" : "paste"
        case "z": return shift ? "redo" : "undo"
        default: return nil
        }
    }

    /// Text pasted from the clipboard.
    public static func insertText(_ text: String) -> [String: Any] { ["method": "Input.insertText", "params": ["text": text]] }

    // MARK: Screencast

    public static func startScreencast(maxWidth: Int = 1400, maxHeight: Int = 1000, quality: Int = 60) -> [String: Any] {
        ["method": "Page.startScreencast",
         "params": ["format": "jpeg", "quality": quality, "maxWidth": maxWidth, "maxHeight": maxHeight, "everyNthFrame": 1] as [String: Any]]
    }
    public static let stopScreencast: [String: Any] = ["method": "Page.stopScreencast"]
    /// Chrome sends the next frame only after the last is acknowledged.
    public static func ack(frameSession: Int) -> [String: Any] { ["method": "Page.screencastFrameAck", "params": ["sessionId": frameSession]] }

    /// What a screencast frame tells the pane: the picture, the size of the page it shows (CSS pixels) and the number to acknowledge.
    public struct Frame: Sendable {
        public var jpeg: Data
        public var pageWidth: Double
        public var pageHeight: Double
        public var ackId: Int
    }

    /// Reads a `Page.screencastFrame` event's params.
    public static func frame(from params: [String: Any]) -> Frame? {
        guard let b64 = params["data"] as? String, let data = Data(base64Encoded: b64), let ack = params["sessionId"] as? Int,
              let meta = params["metadata"] as? [String: Any] else { return nil }
        func number(_ k: String) -> Double? { (meta[k] as? Double) ?? (meta[k] as? Int).map(Double.init) }
        guard let w = number("deviceWidth"), let h = number("deviceHeight"), w > 0, h > 0 else { return nil }
        return Frame(jpeg: data, pageWidth: w, pageHeight: h, ackId: ack)
    }

    /// The page tabs in `/json/list`'s answer (real tabs only: not extensions, workers or DevTools).
    public struct PageInfo: Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var url: String
    }
    public static func pages(fromJSONList data: Data) -> [PageInfo] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard item["type"] as? String == "page", let id = item["id"] as? String else { return nil }
            let url = item["url"] as? String ?? ""
            if url.hasPrefix("devtools://") || url.hasPrefix("chrome-extension://") { return nil }
            return PageInfo(id: id, title: item["title"] as? String ?? "", url: url)
        }
    }
}
