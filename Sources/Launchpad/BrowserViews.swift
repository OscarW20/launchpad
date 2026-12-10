#if os(macOS)
import SwiftUI
import LaunchpadCore

/// "Browser open · 12 min" in the chat header while the shared browser the bots use is open (a bot opened it, perhaps for you to
/// sign in to something), with a Close button so you can see it's still there and shut it yourself. It's one browser shared by all
/// the bots, so it doesn't say which bot opened it. It stays open when a bot finishes, is steered, or another bot starts.
struct BrowserOpenIndicator: View {
    @State private var showing = false

    var body: some View {
        // Checked every few seconds: the host isn't observable, and it can close by itself if the app's helper stops.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let host = SharedBrowserHost.shared
            if host.isOpen, let since = host.heldSince {
                let minutes = max(0, Int(context.date.timeIntervalSince(since) / 60))
                HStack(spacing: 6) {
                    Button { showing.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: host.broker.isLocked ? "lock.fill" : "safari.fill")
                            Text(host.broker.isLocked ? "Browser locked" : (minutes == 0 ? "Browser open" : "Browser open · \(minutes) min"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(.plain)
                    .help("See every tab the bots have open, and lock the browser while you sign in")
                    .popover(isPresented: $showing, arrowEdge: .bottom) { BrowsersPanel() }
                    Button("Close") { Task { await host.closeBrowser() } }
                        .buttonStyle(SoftButtonStyle())
                        .controlSize(.mini)
                        .help("Closes the browser the bots are using. Sign-ins are saved in its profile, so they're still there when the next bot opens it.")
                }
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Theme.accentSoft))
                .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.4), lineWidth: 1))
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Browser open for \(minutes) minutes. Close button")
            }
        }
    }
}

/// Every tab the bots have open: whose it is, where, and how long ago. Release, Close and Bring to front per tab, and a lock
/// to keep the bots out while you sign in to something.
struct BrowsersPanel: View {
    @Environment(AppModel.self) private var model
    @State private var tabs: [BrowserTab] = []
    @State private var locked = SharedBrowserHost.shared.broker.isLocked
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack {
                Text("Browsers").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.text)
                Spacer()
                Toggle(isOn: Binding(get: { locked }, set: { setLock($0) })) {
                    Label("Lock while I sign in", systemImage: locked ? "lock.fill" : "lock.open")
                        .font(.system(size: 11, weight: .medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("While locked, bots can't use the browser. Anything they try is refused with a note that you're signing in.")
            }
            if let gone = SharedBrowserHost.shared.unexpectedExit {
                Label(gone, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if tabs.isEmpty {
                Text(loaded ? "No tabs open for the bots right now." : "Looking…")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondary)
            } else {
                ForEach(tabs) { tab in row(tab) }
            }
            Text("Each bot only sees and drives its own tabs. Sign-ins are shared: the browser keeps one profile, so a sign-in made for one bot works for all of them.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.l)
        .frame(width: 420, alignment: .leading)
        .task {
            while !Task.isCancelled {
                tabs = await SharedBrowserHost.shared.openTabs()
                loaded = true
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func row(_ tab: BrowserTab) -> some View {
        let bot = model.bot(tab.owner.botId)
        let group = tab.owner.scope.isEmpty ? nil : model.group(tab.owner.scope)
        return HStack(alignment: .top, spacing: 10) {
            AvatarView(bot: bot, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text((tab.pinned ? "📌 " : "") + (tab.title.isEmpty ? (tab.url.isEmpty ? "New tab" : tab.url) : tab.title))
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Text([bot?.name ?? tab.owner.botId, group?.displayName, WorkSummary.elapsed(since: tab.openedAt, now: Date())]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Menu {
                Button("Bring to front") { Task { await SharedBrowserHost.shared.bringToFront(tab.targetId) } }
                Button(tab.pinned ? "Let bots close it" : "Keep open (I'm signed in here)") {
                    SharedBrowserHost.shared.broker.setPinned(tab.targetId, !tab.pinned)
                    if let i = tabs.firstIndex(where: { $0.id == tab.id }) { tabs[i].pinned.toggle() }
                }
                Button("Release") { SharedBrowserHost.shared.release(tab.targetId); tabs.removeAll { $0.id == tab.id } }
                Button("Close tab", role: .destructive) {
                    Task { await SharedBrowserHost.shared.closeTab(tab.targetId); tabs.removeAll { $0.id == tab.id } }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Release hides the tab from every bot and leaves it open for you. Close shuts it.")
        }
        .accessibilityElement(children: .combine)
    }

    private func setLock(_ on: Bool) {
        let broker = SharedBrowserHost.shared.broker
        // Locking keeps every open tab too: you're about to sign in, and a bot closing that tab afterwards would lose the sign-in.
        if on { broker.pinAll(); broker.lockBrowser() } else { broker.unlockBrowser() }
        locked = on
    }
}

/// Settings › Browser: whether bots can use each other's tabs in Chrome.
struct BrowserSharingSettingsSection: View {
    @State private var shared = SharedBrowserHost.sharedTabs

    var body: some View {
        Section {
            Toggle("Shared tabs", isOn: Binding(get: { shared }, set: { shared = $0; SharedBrowserHost.sharedTabs = $0 }))
        } header: {
            Text("Browser (Chrome)")
        } footer: {
            Text(shared
                 ? "Every bot can see and use every tab in the browser, including ones you opened: switch between them, read, type, copy things across, close. Sign-ins are shared too. Bots still can't close the browser, wipe sign-ins, or close a tab you've pinned, and the sign-in lock still works."
                 : "Each bot sees and drives only the tabs it opened. Another bot's tabs, and yours, are invisible to it.")
        }
    }
}
#endif
