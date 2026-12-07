#if os(macOS)
import SwiftUI
import AppKit
import LaunchpadCore

// The iPhone simulator beside a chat. macOS won't let us put the Simulator app's window inside Launchpad, so this pane shows a
// live mirror of the simulated screen (a screenshot about twice a second) and passes your clicks and typing through. It drives
// Backend's `SimulatorController` (LaunchpadCore), the same one bots use through the `simulator` tool.

@MainActor
@Observable
final class SimulatorCenter {
    static let shared = SimulatorCenter()

    enum Status: Equatable {
        case idle, booting, building, installing, running, stopped
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "Not running"
            case .booting: return "Booting…"
            case .building: return "Building…"
            case .installing: return "Installing…"
            case .running: return "Running"
            case .stopped: return "Stopped"
            case .failed(let why): return why
            }
        }
        var isBusy: Bool { self == .booting || self == .building || self == .installing }
    }

    var paneOpen = false { didSet { paneOpen ? startMirror() : stopMirror() } }
    private(set) var availability: SimulatorController.Availability?
    private(set) var devices: [SimDevice] = []
    var selected: String? { didSet { UserDefaults.standard.set(selected, forKey: "simulatorDevice") } }
    var projectPath: String { didSet { UserDefaults.standard.set(projectPath, forKey: "simulatorProject") } }
    private(set) var status: Status = .idle
    private(set) var frame: NSImage?
    private(set) var lastApp: SimulatorController.BuiltApp?

    /// Builds run a project's own scripts, so they go inside the same kernel sandbox as the bots (no writes to Launchpad's
    /// control files, its source, or places that run code later).
    private let controller = SimulatorController(buildSandboxProfile: BotSandbox.available
        ? BotSandbox(launchpadRoot: LaunchpadPaths.default.root.path).profile() : nil)
    /// False only on a Mac without `sandbox-exec`; then the first build of each project asks first.
    var buildsSandboxed: Bool { controller.buildSandboxProfile != nil }
    private var mirror: Task<Void, Never>?

    init() {
        selected = UserDefaults.standard.string(forKey: "simulatorDevice")
        projectPath = UserDefaults.standard.string(forKey: "simulatorProject") ?? ""
    }

    var device: SimDevice? { devices.first { $0.udid == selected } }
    var canInput: Bool { availability?.input == true }

    /// Checks Xcode and idb, and lists the devices. Runs off the main thread (each is a short command).
    func refresh() {
        let controller = controller
        Task {
            let (available, found) = await Task.detached { () -> (SimulatorController.Availability, [SimDevice]) in
                let a = controller.availability()
                return (a, a.xcode ? ((try? controller.devices()) ?? []) : [])
            }.value
            availability = available
            devices = found.filter(\.isAvailable)
            if selected == nil || device == nil {
                selected = (devices.first { $0.isBooted && $0.isPhone } ?? devices.first { $0.isPhone } ?? devices.first)?.udid
            }
        }
    }

    func boot() { work(.booting) { c, udid in _ = try c.boot(udid) } }

    func stop() {
        work(.stopped, finish: .stopped) { c, udid in _ = try c.shutdown(udid) }
    }

    func buildAndRun() {
        let path = projectPath
        guard !path.isEmpty else { status = .failed("Choose the app's project folder first."); return }
        status = .building
        let controller = controller
        let udid = selected
        Task {
            do {
                let (app, _) = try await Task.detached { try controller.buildAndRun(project: path, device: udid) }.value
                lastApp = app
                status = .running
            } catch {
                status = .failed(error.localizedDescription)
            }
            refresh()
        }
    }

    func home() { input { c, udid in _ = try c.press(.home, on: udid) } }
    func tap(x: Int, y: Int) { input { c, udid in _ = try c.tap(x: x, y: y, on: udid) } }
    func type(_ text: String) { input { c, udid in _ = try c.type(text, on: udid) } }

    /// Saves the current screen as a PNG and returns where (the composer attaches it).
    func screenshotFile() async -> URL? {
        let controller = controller
        let udid = selected
        guard let data = try? await Task.detached(operation: { try controller.screenshot(udid).1 }).value else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LaunchpadDrops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = dir.appendingPathComponent("Simulator \(f.string(from: Date())).png")
        do { try data.write(to: url) } catch { return nil }
        return url
    }

    private func work(_ busy: Status, finish: Status = .running, _ action: @escaping @Sendable (SimulatorController, String?) throws -> Void) {
        status = busy
        let controller = controller
        let udid = selected
        Task {
            do {
                try await Task.detached { try action(controller, udid) }.value
                status = finish
            } catch {
                status = .failed(error.localizedDescription)
            }
            refresh()
        }
    }

    private func input(_ action: @escaping @Sendable (SimulatorController, String?) throws -> Void) {
        let controller = controller
        let udid = selected
        Task {
            do { try await Task.detached { try action(controller, udid) }.value } catch { status = .failed(error.localizedDescription) }
        }
    }

    /// A screenshot about twice a second while the pane is open and the device is booted.
    private func startMirror() {
        refresh()
        guard mirror == nil else { return }
        let controller = controller
        mirror = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.device?.isBooted == true {
                    let udid = self.selected
                    if let data = try? await Task.detached(operation: { try controller.screenshot(udid).1 }).value, let image = NSImage(data: data) {
                        self.frame = image
                    }
                } else {
                    self?.frame = nil
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func stopMirror() {
        mirror?.cancel()
        mirror = nil
    }
}

/// The pane to the right of the chat.
struct SimulatorPane: View {
    @Environment(AppModel.self) private var model
    let chatId: String
    @State private var typing = ""
    @State private var confirmBuild = false

    private var center: SimulatorCenter { SimulatorCenter.shared }

    var body: some View {
        @Bindable var center = center
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                Label("Simulator", systemImage: "iphone").font(Theme.rounded(.headline, weight: .bold))
                Spacer()
                Button { center.paneOpen = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(Theme.secondary).help("Close the simulator pane").accessibilityLabel("Close simulator pane")
            }
            if let a = center.availability, !a.xcode {
                Text("Xcode isn't installed (or isn't selected), so the simulator can't run. Install Xcode from the App Store, then open this pane again.")
                    .font(.callout).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            } else {
                controls
                screen
                if center.canInput {
                    HStack(spacing: 6) {
                        TextField("Type into the app", text: $typing).textFieldStyle(.roundedBorder)
                            .onSubmit { send() }
                        Button("Send") { send() }.disabled(typing.isEmpty || center.device?.isBooted != true)
                    }
                } else if center.availability != nil {
                    Text("Clicks and typing need idb on this Mac. In Terminal: brew install facebook/fb/idb-companion, then pip3 install fb-idb. You can still build, run, look and take screenshots.")
                        .font(.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Theme.Space.m)
        .frame(width: 380)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.panelSolid)
        .onAppear { center.refresh() }
    }

    @ViewBuilder private var controls: some View {
        @Bindable var center = center
        let booted = center.device?.isBooted == true
        Picker("Device", selection: $center.selected) {
            ForEach(center.devices, id: \.udid) { d in Text("\(d.label)\(d.isBooted ? " · on" : "")").tag(Optional(d.udid)) }
        }
        .labelsHidden()
        HStack(spacing: 6) {
            Text(center.projectPath.isEmpty ? "No project chosen" : (center.projectPath as NSString).abbreviatingWithTildeInPath)
                .font(.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Choose…") { chooseProject() }.controlSize(.small)
                .help("The folder (or .xcodeproj / .xcworkspace) of the app to build")
        }
        HStack(spacing: 6) {
            Button("Boot") { center.boot() }.disabled(booted || center.status.isBusy || center.selected == nil)
            Button("Build & Run") {
                if center.buildsSandboxed || SimulatorTrust.isTrusted(center.projectPath) { center.buildAndRun() } else { confirmBuild = true }
            }
            .buttonStyle(PillButtonStyle()).disabled(center.status.isBusy || center.selected == nil)
            .confirmationDialog("Build this project with full access?", isPresented: $confirmBuild, titleVisibility: .visible) {
                Button("Build & Run") { SimulatorTrust.trust(center.projectPath); center.buildAndRun() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Building runs the project's own build scripts as you, outside the bots' sandbox, so a bot that can write to this folder could slip a script in. Only build projects you trust. You won't be asked again for this folder.")
            }
            Button { center.home() } label: { Image(systemName: "house") }
                .disabled(!booted || !center.canInput).help(center.canInput ? "Home" : "Home needs idb")
            Button { Task { if let url = await center.screenshotFile() { model.attach([url], to: chatId) } } } label: { Image(systemName: "camera") }
                .disabled(!booted).help("Screenshot: attaches it to your message")
            Button { center.stop() } label: { Image(systemName: "stop.fill") }
                .disabled(!booted || center.status.isBusy).help("Shut the simulator down")
        }
        .controlSize(.small)
        HStack(spacing: 6) {
            if center.status.isBusy { ProgressView().controlSize(.small) }
            Text(statusLine).font(.caption)
                .foregroundStyle(isFailure ? Theme.warning : Theme.secondary)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        .help("Rotate isn't available: Xcode's tools can't rotate a simulator, only its own app's menu.")
    }

    private var isFailure: Bool { if case .failed = center.status { return true }; return false }

    private var statusLine: String {
        var line = center.status.text
        if center.status == .running, let app = center.lastApp { line += " · \(app.bundleId)" }
        if center.status == .idle, center.device?.isBooted == true { line = "Booted" }
        return line
    }

    @ViewBuilder private var screen: some View {
        if let image = center.frame {
            GeometryReader { g in
                let fit = fitted(image.size, in: g.size)
                Image(nsImage: image)
                    .resizable()
                    .frame(width: fit.width, height: fit.height)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.line))
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .local) { point in tap(point, shown: fit, pixels: image) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Simulator screen")
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "iphone.slash").font(.system(size: 34)).foregroundStyle(Theme.secondary)
                Text(center.device?.isBooted == true ? "Waiting for the screen…" : "Boot a device, or Build & Run your app.")
                    .font(.callout).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fitted(_ size: CGSize, in box: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return box }
        let s = min(box.width / size.width, box.height / size.height)
        return CGSize(width: size.width * s, height: size.height * s)
    }

    /// A click on the mirror becomes a tap at the same spot on the device, in points (the screenshot is in pixels).
    private func tap(_ point: CGPoint, shown: CGSize, pixels image: NSImage) {
        guard center.canInput, shown.width > 0 else { return }
        let rep = image.representations.first
        let pixelWidth = CGFloat(rep?.pixelsWide ?? Int(image.size.width))
        let pixelHeight = CGFloat(rep?.pixelsHigh ?? Int(image.size.height))
        let scale: CGFloat = pixelWidth >= 1000 ? 3 : 2
        let x = Int(point.x / shown.width * pixelWidth / scale)
        let y = Int(point.y / shown.height * pixelHeight / scale)
        center.tap(x: x, y: y)
    }

    private func send() {
        let text = typing
        guard !text.isEmpty else { return }
        center.type(text)
        typing = ""
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use"
        panel.message = "Choose the app's folder, or its .xcodeproj or .xcworkspace"
        if panel.runModal() == .OK, let url = panel.url { center.projectPath = url.path }
    }
}

/// Project folders you've agreed to build from the pane. Only used when `sandbox-exec` is missing: then building runs a project's
/// own scripts with your access, so the first build of each folder asks.
enum SimulatorTrust {
    private static let key = "simulatorTrustedProjects"

    static func isTrusted(_ path: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(path)
    }

    static func trust(_ path: String) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !path.isEmpty, !list.contains(path) else { return }
        list.append(path)
        UserDefaults.standard.set(list, forKey: key)
    }
}

/// The toolbar button that opens and closes the pane.
struct SimulatorToggle: View {
    var body: some View {
        let open = SimulatorCenter.shared.paneOpen
        Button { SimulatorCenter.shared.paneOpen.toggle() } label: { Label("Simulator", systemImage: open ? "iphone.gen3.radiowaves.left.and.right" : "iphone") }
            .buttonStyle(CircleButtonStyle())
            .help(open ? "Hide the iPhone simulator" : "Show the iPhone simulator beside the chat")
    }
}
#endif
