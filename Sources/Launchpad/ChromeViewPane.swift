#if os(macOS)
import SwiftUI
import AppKit
import LaunchpadCore

/// A live view of the app's Chrome beside the chat (experimental, off by default), like the simulator pane: the tab you pick is
/// streamed as a picture, and your clicks, scrolling and typing are sent to it. Bots keep driving Chrome with Playwright as before;
/// this is for you to watch and join in. It shows Chrome's real tabs, whoever opened them.
@MainActor
@Observable
final class ChromeViewCenter {
    static let shared = ChromeViewCenter()

    var enabled: Bool = UserDefaults.standard.bool(forKey: "chromeView") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "chromeView")
            if !enabled { paneOpen = false }
        }
    }
    var paneOpen = false {
        didSet {
            if paneOpen == oldValue { return }
            if paneOpen { start() } else { stop() }
        }
    }
    private(set) var pages: [ChromeViewInput.PageInfo] = []
    private(set) var selected: String?
    private(set) var image: NSImage?
    private(set) var pageSize: CGSize = .zero
    private(set) var status = ""
    var address = ""

    private var client: ChromeViewClient?
    private var session: String?
    private var tasks: [Task<Void, Never>] = []
    private var switching = false

    var isLive: Bool { client != nil && session != nil }

    // MARK: Lifecycle

    private func start() {
        status = "Connecting to Chrome…"
        let task = Task { [weak self] in
            guard let self else { return }
            let c = ChromeViewClient(port: SharedBrowser.defaultPort)
            do { try await c.connect() } catch {
                self.status = "Chrome isn't open. Open it to see its tabs here."
                return
            }
            self.client = c
            self.status = ""
            self.tasks.append(Task { [weak self] in
                for await event in c.events { self?.handle(event) }
                self?.connectionEnded(c)
            })
            self.tasks.append(Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshPages()
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            })
        }
        tasks.append(task)
    }

    private func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        let c = client, s = session
        client = nil; session = nil; selected = nil; image = nil; pages = []; status = ""
        Task { if let c { if let s { await c.stopShowing(session: s) }; await c.close() } }
    }

    private func connectionEnded(_ c: ChromeViewClient) {
        guard client === c else { return }
        client = nil; session = nil; image = nil; selected = nil
        status = paneOpen ? "Chrome closed. Open it again to carry on." : ""
    }

    /// Starts Chrome (the shared one the bots use) if it isn't open, then connects.
    func openChrome(paths: LaunchpadPaths) {
        guard let url = URL(string: "about:blank") else { return }
        status = "Opening Chrome…"
        Task {
            if await SharedBrowserHost.shared.openForUser(url, paths: paths) {
                self.stop(); self.start()
            } else {
                self.status = "Couldn't open Chrome. Is Google Chrome (or Chromium, Brave or Edge) installed?"
            }
        }
    }

    // MARK: Tabs

    private func refreshPages() async {
        guard let client else { return }
        let list = await client.pages()
        pages = list
        if let selected, !list.contains(where: { $0.id == selected }) {
            // The tab you were looking at closed: move to another.
            self.selected = nil; session = nil; image = nil
        }
        if selected == nil, let next = list.last ?? list.first { await select(next.id) }
        if let selected, let info = list.first(where: { $0.id == selected }), !addressFieldBusy { address = info.url == "about:blank" ? "" : info.url }
    }
    /// True while you're typing in the address bar, so the page's address doesn't overwrite it.
    var addressFieldBusy = false

    func select(_ id: String) async {
        guard let client, !switching, id != selected || session == nil else { return }
        switching = true
        defer { switching = false }
        if let old = session { await client.stopShowing(session: old) }
        session = nil; image = nil
        do {
            session = try await client.show(id)
            selected = id
            status = ""
        } catch {
            status = "Couldn't show that tab: \(error.localizedDescription)"
            selected = nil
        }
    }

    func newTab() {
        guard let url = URL(string: SharedBrowser.endpoint(port: SharedBrowser.defaultPort) + "/json/new?about:blank") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        Task {
            if let (data, _) = try? await URLSession.shared.data(for: request),
               let id = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["id"] as? String {
                await refreshPages()
                await select(id)
            }
        }
    }

    func closeTab(_ id: String) {
        guard let url = URL(string: SharedBrowser.endpoint(port: SharedBrowser.defaultPort) + "/json/close/" + id) else { return }
        Task {
            _ = try? await URLSession.shared.data(from: url)
            if selected == id { selected = nil; session = nil; image = nil }
            await refreshPages()
        }
    }

    // MARK: Events from Chrome

    private func handle(_ event: CDPEvent) {
        switch event.method {
        case "Page.screencastFrame":
            guard event.sessionId == session, let frame = ChromeViewInput.frame(from: event.params) else { return }
            if let img = NSImage(data: frame.jpeg) { image = img }
            pageSize = CGSize(width: frame.pageWidth, height: frame.pageHeight)
            fire(ChromeViewInput.ack(frameSession: frame.ackId))
        case "Target.detachedFromTarget":
            if let s = event.params["sessionId"] as? String, s == session { session = nil; image = nil; selected = nil }
        default: break
        }
    }

    // MARK: Your input

    private func fire(_ message: [String: Any]) {
        guard let client, let session else { return }
        Task { await client.fire(message, session: session) }
    }

    func mouse(_ type: String, x: Double, y: Double, button: ChromeViewInput.Button, clicks: Int, buttons: Int, modifiers: ChromeViewInput.Modifiers) {
        fire(ChromeViewInput.mouse(type: type, x: x, y: y, button: button, clickCount: clicks, buttons: buttons, modifiers: modifiers))
    }
    func wheel(x: Double, y: Double, dx: Double, dy: Double, modifiers: ChromeViewInput.Modifiers) {
        fire(ChromeViewInput.wheel(x: x, y: y, deltaX: dx, deltaY: dy, modifiers: modifiers))
    }
    func key(code: UInt16, characters: String, modifiers: ChromeViewInput.Modifiers) {
        for e in ChromeViewInput.keyEvents(keyCode: code, characters: characters, modifiers: modifiers) { fire(e) }
    }

    func go(_ text: String) {
        guard let client, let session else { return }
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !t.contains("://") && !t.hasPrefix("about:") && !t.hasPrefix("data:") { t = t.contains(".") && !t.contains(" ") ? "https://" + t : "https://www.google.com/search?q=" + (t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t) }
        Task { _ = try? await client.call("Page.navigate", ["url": t], session: session) }
    }
    func back() { evaluate("history.back()") }
    func forward() { evaluate("history.forward()") }
    func reload() { guard let client, let session else { return }; Task { _ = try? await client.call("Page.reload", session: session) } }
    private func evaluate(_ js: String) { guard let client, let session else { return }; Task { _ = try? await client.call("Runtime.evaluate", ["expression": js], session: session) } }
}

// MARK: - Views

struct ChromeViewToggle: View {
    var body: some View {
        let center = ChromeViewCenter.shared
        if center.enabled {
            Button { center.paneOpen.toggle() } label: { Label("Chrome view", systemImage: center.paneOpen ? "macwindow.badge.plus" : "macwindow") }
                .buttonStyle(CircleButtonStyle())
                .help(center.paneOpen ? "Hide the live view of Chrome" : "Show a live view of Chrome beside the chat")
        }
    }
}

struct ChromeViewPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let center = ChromeViewCenter.shared
        VStack(spacing: 0) {
            strip(center)
            Divider()
            HStack(spacing: 6) {
                Button { center.back() } label: { Image(systemName: "chevron.left") }
                Button { center.forward() } label: { Image(systemName: "chevron.right") }
                Button { center.reload() } label: { Image(systemName: "arrow.clockwise") }
                Button { _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first?.activate() } label: { Image(systemName: "arrow.up.forward.app") }
                    .help("Bring Chrome's own window forward (passkey and system sign-in prompts appear there)")
                TextField("Address or search", text: Binding(get: { center.address }, set: { center.address = $0; center.addressFieldBusy = true }), prompt: Text("Address or search"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { center.addressFieldBusy = false; center.go(center.address) }
            }
            .buttonStyle(.borderless)
            .disabled(!center.isLive)
            .padding(8)
            Divider()
            ZStack {
                ChromeInputView(center: center, image: center.image, pageSize: center.pageSize)
                if !center.status.isEmpty || center.image == nil {
                    VStack(spacing: 10) {
                        Text(center.status.isEmpty ? (center.isLive ? "Waiting for the page…" : "No tab to show.") : center.status)
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                        if center.status.hasPrefix("Chrome isn't open") || center.status.hasPrefix("Chrome closed") {
                            Button("Open Chrome") { center.openChrome(paths: model.paths) }
                        }
                    }
                    .padding()
                }
            }
            Divider()
            Text("A picture of Chrome's tab: what you click and type here goes to the real page. Passkey and system sign-in prompts appear in Chrome's own window, not here.")
                .font(.system(size: 10)).foregroundStyle(Theme.secondary)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 560)
        .background(Theme.panelSolid)
    }

    private func strip(_ center: ChromeViewCenter) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(center.pages) { page in
                    HStack(spacing: 6) {
                        Button { Task { await center.select(page.id) } } label: {
                            Text(page.title.isEmpty ? (page.url.isEmpty || page.url == "about:blank" ? "New tab" : page.url) : page.title)
                                .font(.system(size: 11, weight: .semibold)).lineLimit(1).frame(maxWidth: 130, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        Button { center.closeTab(page.id) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                            .buttonStyle(.plain)
                            .help("Close this tab in Chrome")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7).fill(center.selected == page.id ? Theme.accentSoft : Theme.card))
                }
                Button { center.newTab() } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .disabled(!center.isLive)
                    .help("New tab")
            }
            .padding(8)
        }
    }
}

/// The picture of the page, and where your mouse and keyboard are caught.
private struct ChromeInputView: NSViewRepresentable {
    let center: ChromeViewCenter
    let image: NSImage?
    let pageSize: CGSize

    func makeNSView(context: Context) -> InputNSView {
        let v = InputNSView()
        v.center = center
        return v
    }
    func updateNSView(_ v: InputNSView, context: Context) {
        v.image = image
        v.pageSize = pageSize
        v.needsDisplay = true
    }

    final class InputNSView: NSView {
        weak var center: ChromeViewCenter?
        var image: NSImage?
        var pageSize: CGSize = .zero
        private var held = 0

        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.setFill()
            bounds.fill()
            guard let image, let r = fitted() else { return }
            image.draw(in: NSRect(x: r.x, y: r.y, width: r.width, height: r.height), from: .zero, operation: .sourceOver, fraction: 1)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
        }

        private func fitted() -> (x: Double, y: Double, width: Double, height: Double)? {
            guard let image else { return nil }
            return ChromeViewInput.fittedRect(image: (image.size.width, image.size.height), container: (bounds.width, bounds.height))
        }

        /// Where in the page an event happened (nil if it's outside the picture).
        private func pagePoint(_ event: NSEvent) -> (x: Double, y: Double)? {
            guard let r = fitted(), pageSize.width > 0 else { return nil }
            let p = convert(event.locationInWindow, from: nil)
            let inside = p.x >= r.x && p.x <= r.x + r.width && p.y >= r.y && p.y <= r.y + r.height
            guard inside else { return nil }
            return ChromeViewInput.pagePoint(viewPoint: (p.x - r.x, p.y - r.y), imageSize: (r.width, r.height), pageSize: (pageSize.width, pageSize.height))
        }

        private func mods(_ e: NSEvent) -> ChromeViewInput.Modifiers {
            var m: ChromeViewInput.Modifiers = []
            if e.modifierFlags.contains(.shift) { m.insert(.shift) }
            if e.modifierFlags.contains(.control) { m.insert(.control) }
            if e.modifierFlags.contains(.option) { m.insert(.alt) }
            if e.modifierFlags.contains(.command) { m.insert(.meta) }
            return m
        }

        private func send(_ type: String, _ e: NSEvent, button: ChromeViewInput.Button, bit: Int) {
            guard let p = pagePoint(e) else { return }
            if type == "mousePressed" { held |= bit } else if type == "mouseReleased" { held &= ~bit }
            MainActor.assumeIsolated {
                center?.mouse(type, x: p.x, y: p.y, button: button, clicks: type == "mouseMoved" ? 0 : max(1, e.clickCount), buttons: held, modifiers: mods(e))
            }
        }

        override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); send("mousePressed", e, button: .left, bit: 1) }
        override func mouseUp(with e: NSEvent) { send("mouseReleased", e, button: .left, bit: 1) }
        override func mouseDragged(with e: NSEvent) { send("mouseMoved", e, button: .left, bit: 1) }
        override func rightMouseDown(with e: NSEvent) { window?.makeFirstResponder(self); send("mousePressed", e, button: .right, bit: 2) }
        override func rightMouseUp(with e: NSEvent) { send("mouseReleased", e, button: .right, bit: 2) }
        override func otherMouseDown(with e: NSEvent) { send("mousePressed", e, button: .middle, bit: 4) }
        override func otherMouseUp(with e: NSEvent) { send("mouseReleased", e, button: .middle, bit: 4) }
        override func mouseMoved(with e: NSEvent) { send("mouseMoved", e, button: .none, bit: 0) }

        override func scrollWheel(with e: NSEvent) {
            guard let p = pagePoint(e) else { return }
            // AppKit reports "up" as positive; the page wants down as positive.
            MainActor.assumeIsolated { center?.wheel(x: p.x, y: p.y, dx: -e.scrollingDeltaX, dy: -e.scrollingDeltaY, modifiers: mods(e)) }
        }

        override func keyDown(with e: NSEvent) {
            // The app's own shortcuts (Cmd+W, Cmd+Q, …) stay the app's; everything else goes to the page.
            if e.modifierFlags.contains(.command), let c = e.charactersIgnoringModifiers, "wqmh,`".contains(c) { super.keyDown(with: e); return }
            MainActor.assumeIsolated { center?.key(code: e.keyCode, characters: e.characters ?? "", modifiers: mods(e)) }
        }
        override func performKeyEquivalent(with e: NSEvent) -> Bool {
            // Command shortcuts like select all, copy and paste come here first; a page that's focused should get them.
            guard window?.firstResponder === self, e.modifierFlags.contains(.command), let c = e.charactersIgnoringModifiers, "acvxz".contains(c) else { return false }
            keyDown(with: e)
            return true
        }
    }
}

struct ChromeViewSettingsSection: View {
    var body: some View {
        let center = ChromeViewCenter.shared
        Section {
            Toggle("Chrome view", isOn: Binding(get: { center.enabled }, set: { center.enabled = $0 }))
        } header: {
            Text("Chrome view (experimental)")
        } footer: {
            Text("A live view of the Chrome the bots use, beside the chat: pick a tab, watch what the bots do in it, and click, scroll and type in it yourself. Bots still drive Chrome with Playwright as before. It's a picture of the page, so passkey and system sign-in prompts show in Chrome's own window rather than here. Off by default.")
        }
    }
}
#endif
