#if os(macOS)
import Foundation
import LaunchpadCore

/// The app's side of the `move_secret` tool. A bot's request arrives as a file; the app reads the key from one service and writes it to
/// the other with the user's own sign-ins, which never leave this process. The bot gets "done", names and a fingerprint (see `SecretRelayService`).
@MainActor
final class SecretRelayCenter {
    static let shared = SecretRelayCenter()

    private let broker = BrowserBroker()
    private var dir: URL?
    private var service: SecretRelayService?
    private var poller: Task<Void, Never>?
    private var inFlight: Set<String> = []
    /// Tokens of runs that may move secrets without a card (Full freedom in that group). Read from the bridge's thread, so locked.
    private let freeTokens = FreeTokens()
    private var configured = false

    func configure(paths: LaunchpadPaths, secrets: SecretStore) {
        guard !configured else { return }
        configured = true
        dir = paths.approvalRequests.appendingPathComponent("relay", isDirectory: true)
        let b = broker, free = freeTokens
        service = SecretRelayService(
            http: URLSessionRelayHTTP(), credentials: RelayLogins(secrets: secrets),
            authorize: SecretRelayService.processTreeAuthorizer(broker: b, parentOf: PeerProcess.parent(of:)),
            allowed: { free.contains($0.token) })
        startPolling()
    }

    /// The bridge folder and a secret for one run. `free`: this run's group has Full freedom.
    func issue(owner: BrowserOwner, free: Bool, paths: LaunchpadPaths, secrets: SecretStore) -> (dir: String, token: String)? {
        configure(paths: paths, secrets: secrets)
        guard let dir else { return nil }
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("requests", isDirectory: true), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("responses", isDirectory: true), withIntermediateDirectories: true)
        let token = broker.issueToken(for: owner)
        if free { freeTokens.insert(token) }
        return (dir.path, token)
    }

    func revoke(token: String) { broker.revoke(token: token); freeTokens.remove(token) }
    func bind(token: String, rootPid: Int32) { broker.bind(token: token, rootPid: rootPid) }

    private func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                self?.pump()
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func pump() {
        guard let dir, let service else { return }
        for request in SecretRelayIPC.pending(in: dir) where !inFlight.contains(request.id) {
            inFlight.insert(request.id)
            Task { [weak self] in
                let response = await service.handle(request)
                SecretRelayIPC.respond(to: request, with: response, in: dir)
                // What is logged: names and the outcome. Never a value, and never the token.
                RelayLog.log.notice("move_secret \(request.fromProject, privacy: .public) \(request.key, privacy: .public) -> \(request.toProject, privacy: .public) \(request.name, privacy: .public): \(response.ok ? "done" : "refused", privacy: .public)")
                await MainActor.run { _ = self?.inFlight.remove(request.id) }
            }
        }
    }
}

import os
enum RelayLog { static let log = Logger(subsystem: "Launchpad", category: "relay") }

private final class FreeTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var set: Set<String> = []
    func insert(_ t: String) { lock.lock(); set.insert(t); lock.unlock() }
    func remove(_ t: String) { lock.lock(); set.remove(t); lock.unlock() }
    func contains(_ t: String) -> Bool { lock.lock(); defer { lock.unlock() }; return set.contains(t) }
}

private struct URLSessionRelayHTTP: RelayHTTP {
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

/// The user's own Supabase and Vercel sign-ins: the connector's saved token if there is one, otherwise what the service's own command-line
/// tool saved when the user signed in. Read here, in the app, and passed only to those two services' APIs.
private struct RelayLogins: RelayCredentials, @unchecked Sendable {
    let secrets: SecretStore

    func token(for service: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func firstLine(_ url: URL) -> String? {
            (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").first.map(String.init)
        }
        switch service {
        case "supabase":
            if let t = secrets.secret("connector.supabase.env.SUPABASE_ACCESS_TOKEN"), !t.isEmpty { return t }
            return firstLine(home.appendingPathComponent(".supabase/access-token"))
        case "vercel":
            if let t = secrets.secret("connector.vercel.token"), !t.isEmpty { return t }
            for sub in ["Library/Application Support/com.vercel.cli/auth.json", ".local/share/com.vercel.cli/auth.json", ".config/com.vercel.cli/auth.json"] {
                if let data = try? Data(contentsOf: home.appendingPathComponent(sub)),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let t = obj["token"] as? String, !t.isEmpty { return t }
            }
            return nil
        default: return nil
        }
    }
}
#endif
