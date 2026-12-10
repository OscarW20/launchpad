#if os(macOS)
import Foundation
import LaunchpadCore

/// A DevTools-protocol event from Chrome (a screencast frame, a tab detaching, …).
struct CDPEvent: @unchecked Sendable {
    var method: String
    var params: [String: Any]
    var sessionId: String?
}

enum ChromeViewError: LocalizedError {
    case notRunning, closed, failed(String)
    var errorDescription: String? {
        switch self {
        case .notRunning: return "Chrome isn't open."
        case .closed: return "The connection to Chrome closed."
        case .failed(let why): return why
        }
    }
}

/// The Chrome view's own connection to Chrome's browser endpoint, as you (not as a bot): it lists tabs, attaches to the one you're
/// looking at, streams its picture and sends your clicks and keys. It doesn't go through the bots' tab proxy, because it's the app's
/// own window onto the app's own Chrome. Chrome refuses connections that carry a web page's Origin, and this sends none.
actor ChromeViewClient {
    private var task: URLSessionWebSocketTask?
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var continuation: AsyncStream<CDPEvent>.Continuation?
    private(set) var port: Int

    /// Events Chrome sends (consume once).
    nonisolated let events: AsyncStream<CDPEvent>

    init(port: Int) {
        self.port = port
        var c: AsyncStream<CDPEvent>.Continuation?
        events = AsyncStream { c = $0 }
        continuation = c
    }

    var isConnected: Bool { task != nil }

    func connect() async throws {
        guard task == nil else { return }
        guard let versionURL = URL(string: SharedBrowser.endpoint(port: port) + "/json/version") else { throw ChromeViewError.notRunning }
        var request = URLRequest(url: versionURL)
        request.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ws = object["webSocketDebuggerUrl"] as? String, let url = URL(string: ws) else { throw ChromeViewError.notRunning }
        let t = URLSession.shared.webSocketTask(with: url)
        t.maximumMessageSize = 64 << 20
        t.resume()
        task = t
        Task { await self.readLoop(t) }
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        for (_, k) in pending { k.resume(throwing: ChromeViewError.closed) }
        pending = [:]
        continuation?.finish()
    }

    /// Sends a command and waits for its answer.
    func call(_ method: String, _ params: [String: Any] = [:], session: String? = nil) async throws -> [String: Any] {
        guard let task else { throw ChromeViewError.closed }
        let id = nextId
        nextId += 1
        var message: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: message)) ?? Data(), as: UTF8.self)
        return try await withCheckedThrowingContinuation { (k: CheckedContinuation<[String: Any], Error>) in
            pending[id] = k
            task.send(.string(text)) { [weak self] error in
                guard let error else { return }
                Task { await self?.fail(id, error) }
            }
        }
    }

    /// Sends a command without waiting (input events, acknowledgements): a missing answer isn't a problem.
    func fire(_ message: [String: Any], session: String?) {
        guard let task else { return }
        let id = nextId
        nextId += 1
        var m = message
        m["id"] = id
        if let session { m["sessionId"] = session }
        guard let data = try? JSONSerialization.data(withJSONObject: m) else { return }
        task.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func fail(_ id: Int, _ error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func readLoop(_ t: URLSessionWebSocketTask) async {
        while true {
            let message: URLSessionWebSocketTask.Message
            do { message = try await t.receive() } catch { break }
            var text: String?
            switch message {
            case .string(let s): text = s
            case .data(let d): text = String(decoding: d, as: UTF8.self)
            @unknown default: break
            }
            guard let text, let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { continue }
            if let id = object["id"] as? Int {
                guard let k = pending.removeValue(forKey: id) else { continue }
                if let error = object["error"] as? [String: Any] { k.resume(throwing: ChromeViewError.failed(error["message"] as? String ?? "Chrome refused that.")) }
                else { k.resume(returning: object["result"] as? [String: Any] ?? [:]) }
            } else if let method = object["method"] as? String {
                continuation?.yield(CDPEvent(method: method, params: object["params"] as? [String: Any] ?? [:], sessionId: object["sessionId"] as? String))
            }
        }
        if task === t { task = nil }
        for (_, k) in pending { k.resume(throwing: ChromeViewError.closed) }
        pending = [:]
        continuation?.finish()
    }

    // MARK: Tabs

    /// The tabs open in Chrome now.
    func pages() async -> [ChromeViewInput.PageInfo] {
        guard let url = URL(string: SharedBrowser.endpoint(port: port) + "/json/list") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return [] }
        return ChromeViewInput.pages(fromJSONList: data)
    }

    /// Attaches to a tab and starts its picture. Returns the session to send that tab's commands on.
    func show(_ targetId: String) async throws -> String {
        _ = try? await call("Target.activateTarget", ["targetId": targetId])
        let attached = try await call("Target.attachToTarget", ["targetId": targetId, "flatten": true])
        guard let session = attached["sessionId"] as? String else { throw ChromeViewError.failed("Couldn't attach to that tab.") }
        _ = try? await call("Page.enable", session: session)
        let start = ChromeViewInput.startScreencast()
        _ = try await call(start["method"] as? String ?? "", start["params"] as? [String: Any] ?? [:], session: session)
        return session
    }

    /// Stops watching a tab (it stays open).
    func stopShowing(session: String) async {
        _ = try? await call("Page.stopScreencast", session: session)
        _ = try? await call("Target.detachFromTarget", ["sessionId": session])
    }
}
#endif
