#if os(macOS)
import Foundation
import os
import LaunchpadCore

/// The app's side of the `sume` tool. A bot's request arrives as a file; the app reads the key from the Keychain, calls Sume, saves the
/// picture in the bot's own folder and answers with the path and the cost. The key never leaves this process: not into the engine's
/// environment, the tool's output, a bridge file or a log (only the action and the outcome are logged).
@MainActor
final class SumeCenter {
    static let shared = SumeCenter()
    /// The catalog id of the Sume app (see `ConnectorCatalog`).
    nonisolated static let connectorId = "sume"
    nonisolated static let keyAccount = "connector.sume.env.SUME_API_KEY"

    private let broker = BrowserBroker()
    private var dir: URL?
    private var service: SumeService?
    private var poller: Task<Void, Never>?
    private var inFlight: Set<String> = []
    private let runs = RunFolders()
    private var configured = false

    private func configure(paths: LaunchpadPaths, secrets: SecretStore) {
        guard !configured else { return }
        configured = true
        dir = paths.approvalRequests.appendingPathComponent("sume", isDirectory: true)
        let b = broker, runs = runs
        service = SumeService(
            http: SumeHTTP(), key: { secrets.secret(Self.keyAccount) },
            authorize: SumeService.processTreeAuthorizer(broker: b, parentOf: PeerProcess.parent(of:)),
            outputDirectory: { runs.folder(for: $0.token)?.output }, ownRoots: { runs.folder(for: $0.token)?.roots ?? [] })
        poller = Task { [weak self] in
            while !Task.isCancelled { self?.pump(); try? await Task.sleep(nanoseconds: 300_000_000) }
        }
    }

    /// The bridge folder and a secret for one run. `output`: where this run's pictures are saved; `roots`: where its reference pictures may come from.
    func issue(owner: BrowserOwner, roots: [String], output: URL, paths: LaunchpadPaths, secrets: SecretStore) -> (dir: String, token: String)? {
        configure(paths: paths, secrets: secrets)
        guard let dir else { return nil }
        for sub in ["requests", "responses"] { try? FileManager.default.createDirectory(at: dir.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true) }
        let token = broker.issueToken(for: owner)
        runs.set(token, .init(output: output, roots: roots))
        return (dir.path, token)
    }

    func revoke(token: String) { broker.revoke(token: token); runs.remove(token) }
    func bind(token: String, rootPid: Int32) { broker.bind(token: token, rootPid: rootPid) }

    private func pump() {
        guard let dir, let service else { return }
        for request in SumeIPC.pending(in: dir) where !inFlight.contains(request.id) {
            inFlight.insert(request.id)
            Task { [weak self] in
                let response = await service.handle(request)
                SumeIPC.respond(to: request, with: response, in: dir)
                // Logged: the action and the outcome. Never the key, the prompt or the token.
                SumeLog.log.notice("sume \(request.action, privacy: .public): \(response.ok ? "ok" : "refused", privacy: .public)")
                await MainActor.run { _ = self?.inFlight.remove(request.id) }
            }
        }
    }
}

enum SumeLog { static let log = Logger(subsystem: "Launchpad", category: "sume") }

private final class RunFolders: @unchecked Sendable {
    struct Entry { var output: URL; var roots: [String] }
    private let lock = NSLock()
    private var map: [String: Entry] = [:]
    func set(_ t: String, _ e: Entry) { lock.lock(); map[t] = e; lock.unlock() }
    func remove(_ t: String) { lock.lock(); map[t] = nil; lock.unlock() }
    func folder(for t: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return map[t] }
}

private struct SumeHTTP: RelayHTTP {
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}
#endif
