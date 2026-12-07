import Foundation

/// One simulated device, as `xcrun simctl list devices --json` describes it.
public struct SimDevice: Equatable, Sendable, Codable {
    public var udid: String
    public var name: String
    /// "iOS 26.4", from the runtime identifier.
    public var runtime: String
    public var runtimeId: String
    /// "Booted", "Shutdown", "Booting"…
    public var state: String
    public var isAvailable: Bool
    public var deviceType: String

    public init(udid: String, name: String, runtime: String, runtimeId: String, state: String, isAvailable: Bool = true, deviceType: String = "") {
        self.udid = udid; self.name = name; self.runtime = runtime; self.runtimeId = runtimeId
        self.state = state; self.isAvailable = isAvailable; self.deviceType = deviceType
    }

    public var isBooted: Bool { state == "Booted" }
    public var isPhone: Bool { name.hasPrefix("iPhone") || deviceType.contains(".iPhone-") }
    /// "iPhone 17 Pro (iOS 26.4)"
    public var label: String { "\(name) (\(runtime))" }
}

/// What went wrong, in words a bot or the pane can show as they are.
public enum SimulatorError: Error, Equatable, LocalizedError {
    case xcodeMissing
    case notOnThisPlatform
    case noDevices
    case noSuchDevice(String)
    case noProject(String)
    case noScheme(String)
    case buildFailed([String])
    case noApp(String)
    case inputUnavailable
    case failed(String, String)

    public var errorDescription: String? {
        switch self {
        case .xcodeMissing:
            return "Xcode isn't installed (or `xcode-select` points at the Command Line Tools only), so there's no simulator. Install Xcode from the App Store, open it once, then try again."
        case .notOnThisPlatform:
            return "The iPhone simulator only runs on a Mac."
        case .noDevices:
            return "Xcode has no simulated devices. Add one in Xcode > Window > Devices and Simulators."
        case .noSuchDevice(let d):
            return "There's no simulator called \"\(d)\". Ask for `devices` to see the list."
        case .noProject(let p):
            return "No Xcode project or workspace at \(p). Give the .xcodeproj, the .xcworkspace, or the folder holding one."
        case .noScheme(let p):
            return "Couldn't find a scheme to build in \(p). Give `scheme`."
        case .buildFailed(let errors):
            let shown = errors.prefix(10).joined(separator: "\n")
            return "The build failed." + (shown.isEmpty ? " xcodebuild gave no error lines; build it in Xcode to see why." : "\n" + shown)
        case .noApp(let dir):
            return "The build finished but no .app came out in \(dir)."
        case .inputUnavailable:
            return "Taps, typing and swipes need idb and its companion, and one of them isn't on this Mac. Oscar can install them (brew install facebook/fb/idb-companion, and pip3 install fb-idb). Screenshots, logs, launching and opening links work without them."
        case .failed(let what, let why):
            return why.isEmpty ? "\(what) failed." : "\(what) failed: \(why)"
        }
    }
}

/// The exact commands the controller runs. Pure, so they're testable anywhere.
public enum SimulatorCommands {
    public static func simctl(_ args: [String]) -> [String] { ["xcrun", "simctl"] + args }

    public static let listDevices = simctl(["list", "devices", "--json"])
    public static func boot(_ udid: String) -> [String] { simctl(["boot", udid]) }
    /// Waits until the device has finished booting.
    public static func waitForBoot(_ udid: String) -> [String] { simctl(["bootstatus", udid, "-b"]) }
    public static func shutdown(_ udid: String) -> [String] { simctl(["shutdown", udid]) }
    public static func install(_ udid: String, app: String) -> [String] { simctl(["install", udid, app]) }
    public static func uninstall(_ udid: String, bundleId: String) -> [String] { simctl(["uninstall", udid, bundleId]) }
    public static func launch(_ udid: String, bundleId: String) -> [String] {
        simctl(["launch", "--terminate-running-process", udid, bundleId])
    }
    public static func terminate(_ udid: String, bundleId: String) -> [String] { simctl(["terminate", udid, bundleId]) }
    public static func screenshot(_ udid: String, to path: String) -> [String] {
        simctl(["io", udid, "screenshot", "--type=png", path])
    }
    public static func openURL(_ udid: String, url: String) -> [String] { simctl(["openurl", udid, url]) }
    public static func appearance(_ udid: String, dark: Bool) -> [String] { simctl(["ui", udid, "appearance", dark ? "dark" : "light"]) }
    /// The app's recent log lines (its own process only).
    public static func logs(_ udid: String, process: String, minutes: Int) -> [String] {
        simctl(["spawn", udid, "log", "show", "--style", "compact", "--last", "\(max(1, minutes))m",
                "--predicate", "process == \"\(process.replacingOccurrences(of: "\"", with: ""))\""])
    }
    public static let xcodePath = ["xcode-select", "-p"]

    /// `xcodebuild -list -json` for a project or workspace.
    public static func listSchemes(_ project: SimulatorProject) -> [String] {
        ["xcodebuild", "-list", "-json", project.flag, project.path]
    }

    /// A Debug build for the simulator, unsigned, into its own derived-data folder. `-disable-sandbox` lets Swift macros
    /// run when the build itself is already inside a sandbox (a bot's).
    public static func build(_ project: SimulatorProject, scheme: String, udid: String?, derivedData: String) -> [String] {
        let destination = udid.map { "platform=iOS Simulator,id=\($0)" } ?? "generic/platform=iOS Simulator"
        return ["xcodebuild", project.flag, project.path, "-scheme", scheme, "-configuration", "Debug",
                "-sdk", "iphonesimulator", "-destination", destination, "-derivedDataPath", derivedData,
                "CODE_SIGNING_ALLOWED=NO", "OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox", "build"]
    }

    // idb, for input (simctl has no taps or typing).
    public static func idbTap(_ udid: String, x: Int, y: Int) -> [String] { ["idb", "ui", "tap", "--udid", udid, "\(x)", "\(y)"] }
    /// `--` so text starting with a dash is typed, not read as an option.
    public static func idbText(_ udid: String, text: String) -> [String] { ["idb", "ui", "text", "--udid", udid, "--", text] }
    public static func idbSwipe(_ udid: String, from: (Int, Int), to: (Int, Int), seconds: Double) -> [String] {
        ["idb", "ui", "swipe", "--udid", udid, "--duration", String(format: "%.2f", seconds),
         "\(from.0)", "\(from.1)", "\(to.0)", "\(to.1)"]
    }
    public static func idbButton(_ udid: String, button: SimButton) -> [String] { ["idb", "ui", "button", "--udid", udid, button.rawValue] }
}

/// Hardware buttons idb can press.
public enum SimButton: String, CaseIterable, Sendable {
    case home = "HOME", lock = "LOCK", siri = "SIRI", sideButton = "SIDE_BUTTON", applePay = "APPLE_PAY"
}

/// An Xcode project or workspace to build.
public struct SimulatorProject: Equatable, Sendable {
    public var path: String
    public var isWorkspace: Bool
    public init(path: String, isWorkspace: Bool) { self.path = path; self.isWorkspace = isWorkspace }
    var flag: String { isWorkspace ? "-workspace" : "-project" }

    /// A path to a .xcodeproj or .xcworkspace, or a folder holding one (a workspace wins; Xcode's own project-internal
    /// workspace doesn't count).
    public static func find(_ path: String, fileManager fm: FileManager = .default) -> SimulatorProject? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        switch url.pathExtension {
        case "xcworkspace": return fm.fileExists(atPath: url.path) ? SimulatorProject(path: url.path, isWorkspace: true) : nil
        case "xcodeproj": return fm.fileExists(atPath: url.path) ? SimulatorProject(path: url.path, isWorkspace: false) : nil
        default: break
        }
        guard let items = try? fm.contentsOfDirectory(atPath: url.path) else { return nil }
        if let ws = items.sorted().first(where: { $0.hasSuffix(".xcworkspace") }) {
            return SimulatorProject(path: url.appendingPathComponent(ws).path, isWorkspace: true)
        }
        if let proj = items.sorted().first(where: { $0.hasSuffix(".xcodeproj") }) {
            return SimulatorProject(path: url.appendingPathComponent(proj).path, isWorkspace: false)
        }
        return nil
    }
}

/// Reading what simctl and xcodebuild print.
public enum SimulatorParser {
    /// `simctl list devices --json`. Unavailable devices are left out; newest runtime first, then by name.
    public static func devices(json: String) -> [SimDevice] {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let byRuntime = obj["devices"] as? [String: Any] else { return [] }
        var out: [SimDevice] = []
        for (runtimeId, list) in byRuntime {
            for case let d as [String: Any] in (list as? [Any]) ?? [] {
                guard let udid = d["udid"] as? String, let name = d["name"] as? String else { continue }
                let available = d["isAvailable"] as? Bool ?? true
                guard available else { continue }
                out.append(SimDevice(udid: udid, name: name, runtime: runtimeName(runtimeId), runtimeId: runtimeId,
                                     state: d["state"] as? String ?? "", isAvailable: available,
                                     deviceType: d["deviceTypeIdentifier"] as? String ?? ""))
            }
        }
        return out.sorted {
            let a = runtimeVersion($0.runtimeId), b = runtimeVersion($1.runtimeId)
            if a != b { return a.lexicographicallyPrecedes(b) == false }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// "com.apple.CoreSimulator.SimRuntime.iOS-26-4" -> "iOS 26.4".
    public static func runtimeName(_ id: String) -> String {
        let last = id.split(separator: ".").last.map(String.init) ?? id
        let parts = last.split(separator: "-").map(String.init)
        guard let os = parts.first, parts.count > 1 else { return last }
        return os + " " + parts.dropFirst().joined(separator: ".")
    }

    static func runtimeVersion(_ id: String) -> [Int] {
        let last = id.split(separator: ".").last.map(String.init) ?? id
        return last.split(separator: "-").dropFirst().compactMap { Int($0) }
    }

    /// The first scheme in `xcodebuild -list -json` (project or workspace).
    public static func schemes(json: String) -> [String] {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return [] }
        let inner = (obj["project"] as? [String: Any]) ?? (obj["workspace"] as? [String: Any]) ?? [:]
        return inner["schemes"] as? [String] ?? []
    }

    /// xcodebuild's error lines, trimmed of the compiler's drawing, without repeats.
    public static func buildErrors(_ output: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for raw in output.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let r = line.range(of: "error: ") {
                // "|   `- error: …" -> "error: …"; keep "/path/File.swift:12:3: error: …" whole.
                if line.hasPrefix("|") || line.hasPrefix("`") { line = String(line[r.lowerBound...]) }
            } else { continue }
            if line.hasPrefix("** BUILD") { continue }
            if seen.insert(line).inserted { out.append(line) }
        }
        return out
    }

    /// The bundle identifier in an Info.plist (XML or binary).
    public static func bundleId(infoPlist data: Data) -> String? {
        let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return (obj as? [String: Any])?["CFBundleIdentifier"] as? String
    }

    /// The executable name in an Info.plist (what `log` calls the process).
    public static func executable(infoPlist data: Data) -> String? {
        let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return (obj as? [String: Any])?["CFBundleExecutable"] as? String
    }
}

/// The result of one command.
public struct SimCommandResult: Sendable {
    public var status: Int32?
    public var output: String
    public var error: String
    public init(status: Int32?, output: String = "", error: String = "") { self.status = status; self.output = output; self.error = error }
    public var ok: Bool { status == 0 }
}

/// Builds, boots, installs, launches and watches iPhone apps in Xcode's simulator. Every command is a fixed argument
/// list (no shell), so nothing a bot sends is ever run as a command line.
public final class SimulatorController: @unchecked Sendable {
    public typealias Run = @Sendable (_ argv: [String], _ timeout: TimeInterval) -> SimCommandResult

    let run: Run
    let fm: FileManager
    /// Where builds go: one derived-data folder per project.
    public let buildRoot: URL
    /// A `sandbox-exec` profile every `xcodebuild` runs inside. A project's build scripts are its own code, so the app
    /// builds in the same sandbox as the bots (`BotSandbox`). Nil: no sandbox (bots, who are already inside one).
    public let buildSandboxProfile: String?
    /// How long the Xcode/idb check and the device list are reused (the mirror asks several times a second).
    public var availabilityLifetime: TimeInterval = 60
    public var devicesLifetime: TimeInterval = 3
    let now: @Sendable () -> Date

    private let lock = NSLock()
    private var cachedAvailability: (Availability, Date)?
    private var cachedDevices: ([SimDevice], Date)?

    public init(buildRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("launchpad-simulator"),
                buildSandboxProfile: String? = nil, fileManager: FileManager = .default,
                now: @escaping @Sendable () -> Date = Date.init, run: @escaping Run = SimulatorController.runProcess) {
        self.buildRoot = buildRoot
        self.buildSandboxProfile = buildSandboxProfile
        self.fm = fileManager
        self.now = now
        self.run = run
    }

    /// Forgets the cached device list (after booting or shutting down, or when the pane wants a fresh look).
    public func forgetDevices() { lock.lock(); cachedDevices = nil; lock.unlock() }
    /// Forgets everything cached, including whether Xcode and idb are here (after installing one).
    public func forgetAll() { lock.lock(); cachedDevices = nil; cachedAvailability = nil; lock.unlock() }

    /// `xcodebuild` (which runs a project's own scripts) inside the build sandbox, when there is one.
    func sandboxed(_ argv: [String]) -> [String] {
        guard let profile = buildSandboxProfile else { return argv }
        return ["sandbox-exec", "-p", profile] + argv
    }

    // MARK: Tools on this Mac

    public struct Availability: Equatable, Sendable {
        public var xcode: Bool
        public var developerDir: String
        /// idb, for taps, typing, swipes and buttons.
        public var input: Bool
    }

    public func availability() -> Availability {
        lock.lock()
        if let (a, at) = cachedAvailability, now().timeIntervalSince(at) < availabilityLifetime { lock.unlock(); return a }
        lock.unlock()
        let a = checkAvailability()
        lock.lock(); cachedAvailability = (a, now()); lock.unlock()
        return a
    }

    private func checkAvailability() -> Availability {
        #if os(macOS)
        let dir = run(SimulatorCommands.xcodePath, 10)
        let path = dir.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let xcode = dir.ok && path.contains(".app/") && run(SimulatorCommands.simctl(["help"]), 20).ok
        // The client does nothing without its companion (Homebrew), so both must be there.
        let idb = run(["which", "idb_companion"], 10).ok && run(["idb", "--help"], 10).ok
        return Availability(xcode: xcode, developerDir: path, input: idb)
        #else
        return Availability(xcode: false, developerDir: "", input: false)
        #endif
    }

    func requireXcode() throws {
        #if !os(macOS)
        throw SimulatorError.notOnThisPlatform
        #else
        guard availability().xcode else { throw SimulatorError.xcodeMissing }
        #endif
    }

    // MARK: Devices

    public func devices() throws -> [SimDevice] {
        try requireXcode()
        lock.lock()
        if let (d, at) = cachedDevices, now().timeIntervalSince(at) < devicesLifetime { lock.unlock(); return d }
        lock.unlock()
        let r = run(SimulatorCommands.listDevices, 30)
        guard r.ok else { throw SimulatorError.failed("Listing simulators", r.error.trimmed) }
        let found = SimulatorParser.devices(json: r.output)
        lock.lock(); cachedDevices = (found, now()); lock.unlock()
        return found
    }

    /// A device by UDID or name (case-insensitive; "iPhone 17 Pro" picks the newest runtime). Nil: the booted one,
    /// else the first iPhone on the newest runtime.
    public func device(_ query: String?) throws -> SimDevice {
        let all = try devices()
        guard !all.isEmpty else { throw SimulatorError.noDevices }
        let q = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            return all.first(where: \.isBooted) ?? all.first(where: \.isPhone) ?? all[0]
        }
        if let d = all.first(where: { $0.udid.caseInsensitiveCompare(q) == .orderedSame }) { return d }
        if let d = all.first(where: { $0.label.caseInsensitiveCompare(q) == .orderedSame }) { return d }
        let named = all.filter { $0.name.caseInsensitiveCompare(q) == .orderedSame }
        if let d = named.first(where: \.isBooted) ?? named.first { return d }
        throw SimulatorError.noSuchDevice(q)
    }

    /// Boots the device (fine if it's already running) and waits until it's ready.
    @discardableResult
    public func boot(_ query: String?) throws -> SimDevice {
        var d = try device(query)
        defer { forgetDevices() }
        if !d.isBooted {
            let r = run(SimulatorCommands.boot(d.udid), 120)
            if !r.ok && !r.error.contains("current state: Booted") {
                throw SimulatorError.failed("Booting \(d.label)", r.error.trimmed)
            }
        }
        let wait = run(SimulatorCommands.waitForBoot(d.udid), 180)
        guard wait.ok else { throw SimulatorError.failed("Waiting for \(d.label) to boot", wait.error.trimmed) }
        d.state = "Booted"
        return d
    }

    public func shutdown(_ query: String?) throws -> SimDevice {
        let d = try device(query)
        guard d.isBooted else { return d }
        defer { forgetDevices() }
        let r = run(SimulatorCommands.shutdown(d.udid), 60)
        guard r.ok || r.error.contains("current state: Shutdown") else { throw SimulatorError.failed("Shutting down \(d.label)", r.error.trimmed) }
        return d
    }

    // MARK: Build and install

    public struct BuiltApp: Equatable, Sendable {
        public var path: String
        public var bundleId: String
        public var executable: String
    }

    /// Builds a project for the simulator and returns the .app. `scheme` nil picks the project's first scheme.
    public func build(project path: String, scheme: String? = nil, device: String? = nil) throws -> BuiltApp {
        try requireXcode()
        guard let project = SimulatorProject.find(path, fileManager: fm) else { throw SimulatorError.noProject(path) }
        var chosen = scheme?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if chosen.isEmpty {
            let list = run(sandboxed(SimulatorCommands.listSchemes(project)), 120)
            guard let first = SimulatorParser.schemes(json: list.output).first else { throw SimulatorError.noScheme(project.path) }
            chosen = first
        }
        let udid = try? self.device(device).udid
        let derived = derivedData(for: project)
        let r = run(sandboxed(SimulatorCommands.build(project, scheme: chosen, udid: udid, derivedData: derived.path)), 1800)
        guard r.ok else {
            if buildSandboxProfile != nil, r.error.contains("sandbox_apply") {
                throw SimulatorError.failed("The build", "macOS wouldn't start it inside the bots' sandbox (\(r.error.trimmed))")
            }
            throw SimulatorError.buildFailed(SimulatorParser.buildErrors(r.output + "\n" + r.error))
        }
        return try builtApp(in: derived.appendingPathComponent("Build/Products/Debug-iphonesimulator"))
    }

    /// One folder per project path, so two projects never share build products.
    public func derivedData(for project: SimulatorProject) -> URL {
        var hash: UInt64 = 14695981039346656037
        for b in project.path.utf8 { hash = (hash ^ UInt64(b)) &* 1099511628211 }
        let name = URL(fileURLWithPath: project.path).deletingPathExtension().lastPathComponent
        let safe = String(name.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(40))
        return buildRoot.appendingPathComponent("\(safe)-\(String(hash, radix: 16))")
    }

    /// The newest .app in a products folder.
    public func builtApp(in products: URL) throws -> BuiltApp {
        let items = (try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let apps = items.filter { $0.pathExtension == "app" }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for app in apps { if let built = try? self.app(at: app.path) { return built } }
        throw SimulatorError.noApp(products.path)
    }

    /// A built .app and what's in its Info.plist.
    public func app(at path: String) throws -> BuiltApp {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        guard url.pathExtension == "app", let data = fm.contents(atPath: url.appendingPathComponent("Info.plist").path),
              let id = SimulatorParser.bundleId(infoPlist: data) else { throw SimulatorError.noApp(path) }
        return BuiltApp(path: url.path, bundleId: id, executable: SimulatorParser.executable(infoPlist: data) ?? url.deletingPathExtension().lastPathComponent)
    }

    public func install(_ app: BuiltApp, on query: String?) throws -> SimDevice {
        let d = try boot(query)
        let r = run(SimulatorCommands.install(d.udid, app: app.path), 300)
        guard r.ok else { throw SimulatorError.failed("Installing \(app.bundleId)", r.error.trimmed) }
        return d
    }

    /// Launches (restarting it if it's running). Returns the process ID simctl reports.
    public func launch(bundleId: String, on query: String?) throws -> (SimDevice, Int?) {
        let d = try boot(query)
        let r = run(SimulatorCommands.launch(d.udid, bundleId: bundleId), 120)
        guard r.ok else { throw SimulatorError.failed("Launching \(bundleId)", r.error.trimmed) }
        let pid = r.output.split(separator: ":").last.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return (d, pid)
    }

    public func terminate(bundleId: String, on query: String?) throws -> SimDevice {
        let d = try device(query)
        let r = run(SimulatorCommands.terminate(d.udid, bundleId: bundleId), 60)
        guard r.ok || r.error.contains("found nothing to terminate") else { throw SimulatorError.failed("Stopping \(bundleId)", r.error.trimmed) }
        return d
    }

    /// Build, boot, install and launch in one go.
    public func buildAndRun(project: String, scheme: String? = nil, device: String? = nil) throws -> (BuiltApp, SimDevice) {
        let app = try build(project: project, scheme: scheme, device: device)
        let d = try install(app, on: device)
        _ = try launch(bundleId: app.bundleId, on: d.udid)
        return (app, d)
    }

    // MARK: Watching

    /// A PNG of the screen (also what the pane polls for its mirror).
    public func screenshot(_ query: String?) throws -> (SimDevice, Data) {
        let d = try device(query)
        guard d.isBooted else { throw SimulatorError.failed("A screenshot", "\(d.label) isn't running. Boot it first.") }
        try? fm.createDirectory(at: buildRoot, withIntermediateDirectories: true)
        let file = buildRoot.appendingPathComponent("shot-\(UUID().uuidString).png")
        defer { try? fm.removeItem(at: file) }
        let r = run(SimulatorCommands.screenshot(d.udid, to: file.path), 30)
        guard r.ok, let data = fm.contents(atPath: file.path), !data.isEmpty else {
            throw SimulatorError.failed("A screenshot", r.error.trimmed)
        }
        return (d, data)
    }

    /// The app's log lines from the last few minutes, newest last, at most `limit`.
    public func logs(process: String, on query: String?, minutes: Int = 5, limit: Int = 200) throws -> [String] {
        let d = try device(query)
        guard d.isBooted else { throw SimulatorError.failed("Reading logs", "\(d.label) isn't running.") }
        let r = run(SimulatorCommands.logs(d.udid, process: process, minutes: minutes), 60)
        guard r.ok else { throw SimulatorError.failed("Reading logs", r.error.trimmed) }
        let lines = r.output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("Timestamp") && !$0.hasPrefix("Filtering") }
        return Array(lines.suffix(max(1, limit)))
    }

    public func openURL(_ url: String, on query: String?) throws -> SimDevice {
        let d = try boot(query)
        let r = run(SimulatorCommands.openURL(d.udid, url: url), 30)
        guard r.ok else { throw SimulatorError.failed("Opening \(url)", r.error.trimmed) }
        return d
    }

    public func setAppearance(dark: Bool, on query: String?) throws -> SimDevice {
        let d = try boot(query)
        let r = run(SimulatorCommands.appearance(d.udid, dark: dark), 30)
        guard r.ok else { throw SimulatorError.failed("Switching appearance", r.error.trimmed) }
        return d
    }

    // MARK: Input (needs idb)

    /// Points, as on the device's screen (not pixels: an iPhone 17 Pro is 402 x 874).
    public func tap(x: Int, y: Int, on query: String?) throws -> SimDevice {
        try input(query) { SimulatorCommands.idbTap($0, x: x, y: y) }
    }

    public func type(_ text: String, on query: String?) throws -> SimDevice {
        try input(query) { SimulatorCommands.idbText($0, text: text) }
    }

    public func swipe(from: (Int, Int), to: (Int, Int), seconds: Double = 0.3, on query: String?) throws -> SimDevice {
        try input(query) { SimulatorCommands.idbSwipe($0, from: from, to: to, seconds: seconds) }
    }

    public func press(_ button: SimButton, on query: String?) throws -> SimDevice {
        try input(query) { SimulatorCommands.idbButton($0, button: button) }
    }

    private func input(_ query: String?, _ argv: (String) -> [String]) throws -> SimDevice {
        guard availability().input else { throw SimulatorError.inputUnavailable }
        let d = try device(query)
        guard d.isBooted else { throw SimulatorError.failed("Input", "\(d.label) isn't running. Boot it first.") }
        let r = run(argv(d.udid), 30)
        guard r.ok else { throw SimulatorError.failed("Input", r.error.trimmed) }
        return d
    }

    // MARK: Running commands

    /// PATH plus where idb and its companion get installed but an app opened from the Dock doesn't look: Homebrew, and
    /// pip's per-user `~/Library/Python/<version>/bin` (newest version first).
    public static func searchPath(_ current: String?, home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                                  fileManager fm: FileManager = .default) -> String {
        var dirs = (current ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let python = home + "/Library/Python"
        let versions = ((try? fm.contentsOfDirectory(atPath: python)) ?? [])
            .filter { $0.first?.isNumber == true }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for extra in ["/opt/homebrew/bin", "/usr/local/bin"] + versions.map({ "\(python)/\($0)/bin" }) where !dirs.contains(extra) {
            dirs.append(extra)
        }
        return dirs.joined(separator: ":")
    }

    /// Runs a program by name through `/usr/bin/env` (no shell), with a timeout.
    public static let runProcess: Run = { argv, timeout in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = argv
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath(env["PATH"])
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return SimCommandResult(status: nil, error: "\(argv.first ?? "") couldn't start") }
        let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        // Read both pipes together so a chatty build can't fill one and stall.
        let group = DispatchGroup()
        var errData = Data()
        group.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        stop.cancel()
        return SimCommandResult(status: p.terminationStatus, output: String(decoding: outData, as: UTF8.self),
                                error: String(decoding: errData, as: UTF8.self))
    }
}

private extension String {
    var trimmed: String {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 600 ? String(t.prefix(600)) + "…" : t
    }
}
