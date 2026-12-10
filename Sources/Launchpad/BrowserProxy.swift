#if os(macOS)
import Foundation
import Network
import CryptoKit
import os
import LaunchpadCore

/// The proxy between each bot's Playwright and Chrome. A bot connects to `ws://127.0.0.1:<port>/<token>`; the token (issued per run
/// by `BrowserBroker`) says which bot it is, so the path can't be used to pose as another. Every message goes through a `CDPFilter`,
/// so the bot only sees and drives its own tabs. Nothing but 127.0.0.1 can connect, and an unknown token gets a 403.
final class BrowserProxy: @unchecked Sendable {
    let broker: BrowserBroker
    private let queue = DispatchQueue(label: "launchpad.browser-proxy")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ProxyConnection] = [:]
    private(set) var port: Int?
    /// Chrome's browser-level debugger address, read fresh for each connection.
    private let chromeEndpoint: @Sendable () async -> URL?

    init(broker: BrowserBroker, chromeEndpoint: @escaping @Sendable () async -> URL?) {
        self.broker = broker
        self.chromeEndpoint = chromeEndpoint
    }

    /// Starts listening on a free local port; returns it (or nil if it couldn't).
    func start() -> Int? {
        if let port { return port }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let l = try? NWListener(using: params, on: .any) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        guard l.state == .ready, let p = l.port?.rawValue else { l.cancel(); return nil }
        listener = l
        port = Int(p)
        return port
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
        queue.async { [self] in
            for c in connections.values { c.close() }
            connections = [:]
        }
    }

    /// The address a bot of `owner` connects to for one run.
    func endpoint(token: String) -> String? {
        guard let port else { return nil }
        return "ws://127.0.0.1:\(port)/\(token)"
    }

    private func accept(_ conn: NWConnection) {
        let c = ProxyConnection(conn: conn, broker: broker, chromeEndpoint: chromeEndpoint, queue: queue)
        let id = ObjectIdentifier(c)
        connections[id] = c
        c.onClose = { [weak self] in self?.queue.async { self?.connections[id] = nil } }
        c.start()
    }
}

/// One bot's connection: the HTTP upgrade, then WebSocket frames both ways.
private final class ProxyConnection: @unchecked Sendable {
    let conn: NWConnection
    let broker: BrowserBroker
    let chromeEndpoint: @Sendable () async -> URL?
    let queue: DispatchQueue
    var onClose: (() -> Void)?

    private var buffer = Data()
    private var upgraded = false
    private var filter: CDPFilter?
    private var upstream: URLSessionWebSocketTask?
    private var closed = false
    private var fragments = Data()
    private var bindRetries = 0
    private static let log = Logger(subsystem: "Launchpad", category: "browser")

    init(conn: NWConnection, broker: BrowserBroker, chromeEndpoint: @escaping @Sendable () async -> URL?, queue: DispatchQueue) {
        self.conn = conn
        self.broker = broker
        self.chromeEndpoint = chromeEndpoint
        self.queue = queue
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
            if case .cancelled = state { self?.close() }
        }
        conn.start(queue: queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        upstream?.cancel(with: .goingAway, reason: nil)
        conn.cancel()
        onClose?()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.process()
            }
            if isComplete || error != nil { self.close(); return }
            self.receive()
        }
    }

    private func process() {
        if !upgraded { handshake() }
        if upgraded { frames() }
    }

    // MARK: HTTP upgrade

    private func handshake() {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 16_384 { refuse(400) }
            return
        }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        let rawHead = Data(buffer[buffer.startIndex..<end.upperBound])
        buffer.removeSubrange(buffer.startIndex..<end.upperBound)
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count >= 2, first[0] == "GET" else { return refuse(400) }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        }
        // Browsers send an Origin; a local page must not be able to reach this. Playwright doesn't send one.
        if headers["origin"] != nil { return refuse(403) }
        let token = String(first[1]).split(separator: "?").first.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        // The token is in the bot's Playwright command line, which another process of the same user could read, so it only counts
        // from a process inside the run it was issued to.
        var verdict = broker.check(token: token, peerPid: peerPid(), parentOf: PeerProcess.parent(of:))
        if verdict == .notBoundYet, bindRetries < 24 {
            // The engine's start is recorded a moment after it launches; its Browser server can connect first. Look again shortly.
            bindRetries += 1
            buffer = rawHead + buffer
            queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in if let self, !self.closed { self.handshake() } }
            return
        }
        let owner: BrowserOwner
        switch verdict {
        case .owner(let o):
            owner = o
        case .peerUnknown(let o):
            // The OS couldn't tell us who is connecting. The token is valid and belongs to a live run, so let it through rather than
            // break every bot's browser, and say so in the log.
            Self.log.warning("Browser proxy: \(verdict.reason, privacy: .public); allowed on the token alone")
            owner = o
        default:
            Self.log.error("Browser proxy refused a connection: \(verdict.reason, privacy: .public)")
            return refuse(403)
        }
        guard headers["upgrade"]?.lowercased() == "websocket", let key = headers["sec-websocket-key"] else { return refuse(400) }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        upgraded = true
        filter = CDPFilter(owner: owner, broker: broker)
        connectUpstream()
    }

    /// The process at the other end of this connection (nil if it can't be found).
    private func peerPid() -> Int32? {
        guard case let .hostPort(_, remote)? = conn.currentPath?.remoteEndpoint,
              case let .hostPort(_, local)? = conn.currentPath?.localEndpoint else { return nil }
        return PeerProcess.pid(clientPort: remote.rawValue, serverPort: local.rawValue)
    }

    private func refuse(_ status: Int) {
        let text = status == 403 ? "Forbidden" : "Bad Request"
        conn.send(content: Data("HTTP/1.1 \(status) \(text)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                  completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    // MARK: Chrome side

    private func connectUpstream() {
        let chrome = chromeEndpoint
        Task { [weak self] in
            guard let url = await chrome() else { self?.queue.async { self?.close() }; return }
            self?.queue.async {
                guard let self, !self.closed else { return }
                let task = URLSession.shared.webSocketTask(with: url)
                task.maximumMessageSize = 64 << 20
                self.upstream = task
                task.resume()
                self.readUpstream(task)
                if var f = self.filter {
                    let out = f.start()
                    self.filter = f
                    self.deliver(out)
                }
            }
        }
    }

    private func readUpstream(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                switch result {
                case .failure: self.close()
                case .success(let message):
                    var text: String?
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(decoding: d, as: UTF8.self)
                    @unknown default: break
                    }
                    if let text, let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], var f = self.filter {
                        let out = f.fromChrome(obj)
                        self.filter = f
                        self.deliver(out)
                    }
                    self.readUpstream(task)
                }
            }
        }
    }

    private func deliver(_ out: CDPFilter.Output) {
        for m in out.toClient { sendFrame(m) }
        for m in out.toChrome {
            guard let data = try? JSONSerialization.data(withJSONObject: m), let s = String(data: data, encoding: .utf8) else { continue }
            upstream?.send(.string(s)) { _ in }
        }
    }

    // MARK: WebSocket framing (bot side)

    private func sendFrame(_ object: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
        var header = Data([0x81])
        if body.count < 126 { header.append(UInt8(body.count)) }
        else if body.count < 65_536 { header.append(126); header.append(contentsOf: withUnsafeBytes(of: UInt16(body.count).bigEndian, Array.init)) }
        else { header.append(127); header.append(contentsOf: withUnsafeBytes(of: UInt64(body.count).bigEndian, Array.init)) }
        conn.send(content: header + body, completion: .contentProcessed { _ in })
    }

    private func frames() {
        while buffer.count >= 2 {
            let b0 = buffer[buffer.startIndex], b1 = buffer[buffer.startIndex + 1]
            let opcode = b0 & 0x0F, fin = b0 & 0x80 != 0, masked = b1 & 0x80 != 0
            var length = Int(b1 & 0x7F), offset = 2
            if length == 126 {
                guard buffer.count >= 4 else { return }
                length = Int(buffer[buffer.startIndex + 2]) << 8 | Int(buffer[buffer.startIndex + 3]); offset = 4
            } else if length == 127 {
                guard buffer.count >= 10 else { return }
                var v: UInt64 = 0
                for i in 0..<8 { v = v << 8 | UInt64(buffer[buffer.startIndex + 2 + i]) }
                guard v < UInt64(64 << 20) else { return close() }
                length = Int(v); offset = 10
            }
            let total = offset + (masked ? 4 : 0) + length
            guard buffer.count >= total else { return }
            var payload = Data(buffer[(buffer.startIndex + offset + (masked ? 4 : 0))..<(buffer.startIndex + total)])
            if masked {
                let key = Array(buffer[(buffer.startIndex + offset)..<(buffer.startIndex + offset + 4)])
                for i in 0..<payload.count { payload[i] ^= key[i % 4] }
            }
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + total))
            switch opcode {
            case 0x8: close(); return
            case 0x9:
                var pong = Data([0x8A, UInt8(min(payload.count, 125))]); pong.append(payload.prefix(125))
                conn.send(content: pong, completion: .contentProcessed { _ in })
            case 0x1, 0x0:
                fragments.append(payload)
                if fin {
                    let whole = fragments; fragments = Data()
                    if let obj = (try? JSONSerialization.jsonObject(with: whole)) as? [String: Any], var f = filter {
                        let out = f.fromClient(obj)
                        filter = f
                        deliver(out)
                    }
                }
            default: break
            }
        }
    }
}
#endif
