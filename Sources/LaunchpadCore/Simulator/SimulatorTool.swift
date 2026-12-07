import Foundation

/// The `simulator` tool bots get through launchpad-chat: one tool, an `action` and its arguments. It drives
/// `SimulatorController` with fixed argument lists, so a bot never gets a shell through it.
public struct SimulatorTool {
    public static let name = "simulator"
    public static let actions = ["status", "devices", "boot", "shutdown", "build", "run", "install", "launch", "stop",
                                 "screenshot", "logs", "open_url", "appearance", "tap", "type", "swipe", "button"]

    let controller: SimulatorController
    public init(controller: SimulatorController = SimulatorController()) { self.controller = controller }

    /// MCP content items (text, and an image for screenshots), and whether it's an error.
    public func call(_ args: [String: Any]) -> (content: [[String: Any]], isError: Bool) {
        do {
            return try perform(args)
        } catch let e as SimulatorError {
            return (Self.text(e.errorDescription ?? "The simulator failed."), true)
        } catch {
            return (Self.text("The simulator failed: \(error.localizedDescription)"), true)
        }
    }

    static func text(_ s: String) -> [[String: Any]] { [["type": "text", "text": s]] }

    private func perform(_ args: [String: Any]) throws -> (content: [[String: Any]], isError: Bool) {
        let action = str(args["action"]).lowercased()
        let device = optional(args["device"])
        func done(_ s: String) -> (content: [[String: Any]], isError: Bool) { (Self.text(s), false) }

        switch action {
        case "status":
            let a = controller.availability()
            guard a.xcode else { throw SimulatorError.xcodeMissing }
            let booted = try controller.devices().filter(\.isBooted).map(\.label)
            return done("Xcode: \(a.developerDir). Running: \(booted.isEmpty ? "none" : booted.joined(separator: ", ")). "
                        + (a.input ? "Taps and typing: available (idb)." : "Taps and typing: not available (idb or its companion isn't installed); screenshots, logs, launch and open_url work."))
        case "devices":
            let all = try controller.devices()
            guard !all.isEmpty else { throw SimulatorError.noDevices }
            let lines = all.prefix(40).map { "\($0.isBooted ? "● " : "  ")\($0.label)  \($0.udid)" }
            return done(lines.joined(separator: "\n") + (all.count > 40 ? "\n… and \(all.count - 40) more" : ""))
        case "boot":
            return done("\(try controller.boot(device).label) is running.")
        case "shutdown":
            return done("\(try controller.shutdown(device).label) is shut down.")
        case "build":
            let app = try controller.build(project: try required(args, "project"), scheme: optional(args["scheme"]), device: device)
            return done("Built \(app.bundleId) at \(app.path).")
        case "run":
            let (app, d) = try controller.buildAndRun(project: try required(args, "project"), scheme: optional(args["scheme"]), device: device)
            return done("Built, installed and launched \(app.bundleId) on \(d.label). Take a screenshot to see it.")
        case "install":
            let app = try controller.app(at: try required(args, "app"))
            return done("Installed \(app.bundleId) on \(try controller.install(app, on: device).label).")
        case "launch":
            let (d, pid) = try controller.launch(bundleId: try required(args, "bundle_id"), on: device)
            return done("Launched on \(d.label)" + (pid.map { " (process \($0))." } ?? "."))
        case "stop":
            return done("Stopped on \(try controller.terminate(bundleId: try required(args, "bundle_id"), on: device).label).")
        case "screenshot":
            let (d, png) = try controller.screenshot(device)
            return ([["type": "text", "text": "Screenshot of \(d.label)."],
                     ["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"]], false)
        case "logs":
            let process = try required(args, "process")
            let lines = try controller.logs(process: process, on: device, minutes: int(args["minutes"]) ?? 5, limit: 200)
            return done(lines.isEmpty ? "No log lines from \(process) in that time." : lines.joined(separator: "\n"))
        case "open_url":
            let url = try required(args, "url")
            return done("Opened \(url) on \(try controller.openURL(url, on: device).label).")
        case "appearance":
            let dark = str(args["mode"]).lowercased() == "dark"
            return done("\(try controller.setAppearance(dark: dark, on: device).label) is in \(dark ? "dark" : "light") mode.")
        case "tap":
            guard let x = int(args["x"]), let y = int(args["y"]) else { return (Self.text("Give x and y in points."), true) }
            return done("Tapped (\(x), \(y)) on \(try controller.tap(x: x, y: y, on: device).label).")
        case "type":
            let text = str(args["text"])
            guard !text.isEmpty else { return (Self.text("Give the text to type."), true) }
            return done("Typed on \(try controller.type(text, on: device).label).")
        case "swipe":
            guard let x1 = int(args["x"]), let y1 = int(args["y"]), let x2 = int(args["to_x"]), let y2 = int(args["to_y"]) else {
                return (Self.text("Give x, y, to_x and to_y in points."), true)
            }
            return done("Swiped on \(try controller.swipe(from: (x1, y1), to: (x2, y2), on: device).label).")
        case "button":
            guard let b = SimButton(rawValue: str(args["button"]).uppercased()) else {
                return (Self.text("Give a button: " + SimButton.allCases.map { $0.rawValue.lowercased() }.joined(separator: ", ") + "."), true)
            }
            return done("Pressed \(b.rawValue.lowercased()) on \(try controller.press(b, on: device).label).")
        default:
            return (Self.text("Give an action: " + Self.actions.joined(separator: ", ") + "."), true)
        }
    }

    private func str(_ v: Any?) -> String { v as? String ?? (v.map { "\($0)" } ?? "") }
    private func optional(_ v: Any?) -> String? {
        let s = str(v).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
    private func required(_ args: [String: Any], _ key: String) throws -> String {
        guard let v = optional(args[key]) else { throw SimulatorError.failed("That action", "give `\(key)`") }
        return v
    }
    private func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d.rounded()) }
        if let s = v as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    public static var schema: [String: Any] {
        let s = "string", i = "integer"
        return [
            "name": name,
            "description": "Test iPhone and iPad apps in Xcode's simulator: build and run a project, then look (screenshot), read logs, open links, and tap, type and swipe. Actions: status, devices, boot, shutdown, build, run (build + install + launch), install, launch, stop, screenshot, logs, open_url, appearance, tap, type, swipe, button. Coordinates are points on the device screen, from a screenshot (pixels divided by the screen scale, usually 3). Oscar sees the same device in the simulator pane.",
            "inputSchema": ["type": "object", "properties": [
                "action": ["type": s, "enum": actions],
                "device": ["type": s, "description": "Device name or UDID, e.g. \"iPhone 17 Pro\". Leave out for the running one."],
                "project": ["type": s, "description": "build/run: the .xcodeproj, .xcworkspace, or the folder holding one"],
                "scheme": ["type": s, "description": "build/run: the scheme (default: the project's first)"],
                "app": ["type": s, "description": "install: path to a built .app"],
                "bundle_id": ["type": s, "description": "launch/stop: the app's bundle ID"],
                "process": ["type": s, "description": "logs: the app's executable name"],
                "minutes": ["type": i, "minimum": 1, "maximum": 60, "description": "logs: how far back (default 5)"],
                "url": ["type": s, "description": "open_url: a web link or the app's own scheme"],
                "mode": ["type": s, "enum": ["light", "dark"], "description": "appearance"],
                "x": ["type": i], "y": ["type": i], "to_x": ["type": i], "to_y": ["type": i],
                "text": ["type": s, "description": "type: what to type into the focused field"],
                "button": ["type": s, "enum": SimButton.allCases.map { $0.rawValue.lowercased() }],
            ] as [String: Any], "required": ["action"]] as [String: Any],
        ]
    }
}
