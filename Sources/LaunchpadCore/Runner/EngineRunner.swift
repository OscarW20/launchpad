import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A running engine. Read `events` until it ends; call `cancel()` for the Stop button.
public final class RunHandle: @unchecked Sendable {
    public let events: AsyncStream<RunEvent>
    private let onCancel: @Sendable () -> Void

    init(events: AsyncStream<RunEvent>, onCancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.onCancel = onCancel
    }

    public func cancel() { onCancel() }
}

/// Launches Claude Code or Codex (or calls a local model's server) for one message and streams what it does.
///
/// The stream always ends with exactly one of `.finished`, `.failed` or `.stopped`.
public final class EngineRunner: @unchecked Sendable {
    public let locator: CLILocator

    /// Called with the invocation and the engine's process id right after it starts (the app ties a run's browser token to it).
    /// Called when the engine reported success but wrote no text, with its raw result line (the app logs it, never shows it).
    public var onBlankResult: (@Sendable (EngineInvocation, String) -> Void)?

    /// How long the engine process may keep running after it has sent its final result before the app ends it. The reply, its cost and
    /// its session are all in by then; a process that lingers (waiting on a tool server or a background job it started) would otherwise
    /// keep the chat "working" for as long as it likes.
    public var lingerGrace: TimeInterval = 10
    /// Called when a process was still running `after` seconds after its result: the invocation, the process id, how long it had
    /// lingered, and the commands of its child processes then (so the app can log what was holding it).
    public var onLingered: (@Sendable (EngineInvocation, Int32, Double, String) -> Void)?

    /// Called once, when the engine reports which apps it started and how it went (the app says so in the chat if one failed).
    public var onMCPStatus: (@Sendable (EngineInvocation, [MCPServerStatus]) -> Void)?

    public var onProcessStart: (@Sendable (EngineInvocation, Int32) -> Void)?

    public init(locator: CLILocator = CLILocator()) {
        self.locator = locator
    }

    public func run(_ invocation: EngineInvocation) -> RunHandle {
        let state = RunState()
        var continuation: AsyncStream<RunEvent>.Continuation!
        let stream = AsyncStream<RunEvent>(bufferingPolicy: .unbounded) { continuation = $0 }
        let cont = continuation!

        let handle = RunHandle(events: stream) { state.cancel() }

        let onStart = onProcessStart
        let onBlank = onBlankResult
        let onMCP = onMCPStatus
        let grace = lingerGrace
        let onLinger = onLingered
        Self.spawnThread { [locator] in
            Self.execute(invocation, locator: locator, state: state, onStart: onStart, onBlank: onBlank, onMCP: onMCP, lingerGrace: grace, onLingered: onLinger, emit: { cont.yield($0) })
            cont.finish()
        }
        cont.onTermination = { reason in
            if case .cancelled = reason { state.cancel() }
        }
        return handle
    }

    /// Blocking pipe reads get their own threads so they never starve the shared queues.
    static func spawnThread(_ body: @escaping @Sendable () -> Void) {
        let t = Thread { body() }
        t.stackSize = 1 << 20
        t.start()
    }

    private static func execute(_ inv: EngineInvocation, locator: CLILocator, state: RunState, onStart: (@Sendable (EngineInvocation, Int32) -> Void)? = nil, onBlank: (@Sendable (EngineInvocation, String) -> Void)? = nil,
                                onMCP: (@Sendable (EngineInvocation, [MCPServerStatus]) -> Void)? = nil, lingerGrace: TimeInterval = 10, onLingered: (@Sendable (EngineInvocation, Int32, Double, String) -> Void)? = nil, emit: @escaping (RunEvent) -> Void) {
        if inv.engine == .local {
            guard let request = inv.local else {
                emit(.failed(LocalModelErrors.badURL(nil)))
                return
            }
            LocalModelClient.run(request, state: state, emit: emit)
            return
        }
        guard let executable = locator.locate(inv.engine) else {
            emit(.failed(ErrorClassifier.cliMissing(inv.engine)))
            return
        }
        let parser: StreamParser = inv.engine == .claude ? ClaudeStreamParser() : CodexStreamParser()

        let process = Process()
        let launch = inv.launch(executable: executable)
        process.executableURL = launch.executable
        process.arguments = launch.arguments
        process.currentDirectoryURL = inv.workingDirectory
        // Not a copy of Launchpad's environment: a bot's shell commands inherit this, and what they print goes back to the model.
        process.environment = EngineEnvironment.build(base: locator.environment(), extra: inv.environment, engine: inv.engine)
        let stdout = Pipe(), stderr = Pipe(), stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin

        do {
            try process.run()
        } catch {
            emit(.failed(ErrorClassifier.classify(engine: inv.engine, text: "\(error.localizedDescription)", exitCode: 127)))
            return
        }
        onStart?(inv, process.processIdentifier)
        guard state.attach(process) else {
            // Stop was pressed before the process started.
            process.terminate()
            process.waitUntilExit()
            emit(.stopped)
            return
        }

        // Send the prompt, then close stdin so the engine knows the message is complete.
        let input = stdin.fileHandleForWriting
        try? input.write(contentsOf: Data(inv.stdin.utf8))
        try? input.close()

        // Drain stderr in the background so the pipe never fills up and blocks the engine.
        let errBuffer = LockedBuffer(limit: 64 * 1024)
        let errDone = DispatchSemaphore(value: 0)
        Self.spawnThread {
            let h = stderr.fileHandleForReading
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                errBuffer.append(chunk)
            }
            errDone.signal()
        }

        // Read stdout on its own thread. If the engine leaves a child process behind that still
        // holds the pipe open, we stop waiting shortly after the engine itself exits.
        let gate = EmitGate(emit: emit)
        let readDone = DispatchSemaphore(value: 0)
        Self.spawnThread {
            var lineBuffer = Data()
            var reportedMCP = false
            let out = stdout.fileHandleForReading
            func handle(line: Data) {
                guard let text = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { return }
                for event in parser.parse(line: text) { gate.offer(event) }
                if !reportedMCP, !parser.mcpServers.isEmpty { reportedMCP = true; onMCP?(inv, parser.mcpServers) }
            }
            while true {
                let chunk = out.availableData
                if chunk.isEmpty { break }
                lineBuffer.append(chunk)
                while let nl = lineBuffer.firstIndex(of: 0x0A) {
                    let line = lineBuffer[lineBuffer.startIndex..<nl]
                    lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
                    handle(line: Data(line))
                }
            }
            if !lineBuffer.isEmpty { handle(line: lineBuffer) }
            readDone.signal()
        }

        // Once the final result is in the run is over, whatever the process does next. Give it a moment to exit by itself, then end it
        // (SIGTERM, then SIGKILL): children it started are left alone, as when it exits normally.
        let pid = process.processIdentifier
        Self.spawnThread {
            var since: Date?
            while process.isRunning {
                if gate.isTerminal {
                    let start = since ?? Date()
                    since = start
                    let waited = Date().timeIntervalSince(start)
                    if waited >= lingerGrace {
                        onLingered?(inv, pid, waited, ProcessTree.describeDescendants(of: pid))
                        process.terminate()
                        Thread.sleep(forTimeInterval: 3)
                        if process.isRunning { kill(pid, SIGKILL) }
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        process.waitUntilExit()
        _ = readDone.wait(timeout: .now() + (state.isCancelled ? 0.5 : 3))
        _ = errDone.wait(timeout: .now() + 0.5)
        if let line = parser.blankResultLine { onBlank?(inv, line) }
        let (terminal, engineError) = gate.close()
        if terminal { return }

        if state.isCancelled {
            emit(.stopped)
            return
        }
        let status = process.terminationStatus
        let errText = errBuffer.string
        if let engineError {
            let combined = errText.isEmpty ? engineError : engineError + "\n" + errText
            emit(.failed(ErrorClassifier.classify(engine: inv.engine, text: combined, exitCode: status)))
        } else if status == 0 && parser.isComplete {
            emit(.finished(resultText: nil))
        } else {
            let text = [parser.lastError, errText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            emit(.failed(ErrorClassifier.classify(engine: inv.engine, text: text, exitCode: status)))
        }
    }
}

/// Shared between the run and the Stop button.
final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelHook: (@Sendable () -> Void)?
    private(set) var isCancelledFlag = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return isCancelledFlag
    }

    /// Returns false if Stop was already pressed.
    func attach(_ p: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        process = p
        return !isCancelledFlag
    }

    /// For runs without a process (local models): what Stop does. Returns false if Stop was already pressed.
    func attach(cancel: @escaping @Sendable () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        cancelHook = cancel
        return !isCancelledFlag
    }

    func cancel() {
        lock.lock()
        guard !isCancelledFlag else { lock.unlock(); return }
        isCancelledFlag = true
        let p = process
        let hook = cancelHook
        lock.unlock()
        hook?()

        guard let p, p.isRunning else { return }
        p.interrupt() // SIGINT first: lets the engine save its session cleanly
        let pid = p.processIdentifier
        EngineRunner.spawnThread {
            // Then end the engine and anything it started (dev servers, test runners…):
            // SIGTERM after 1.5s, SIGKILL after 4s.
            Thread.sleep(forTimeInterval: 1.5)
            ProcessTree.signal(root: pid, SIGTERM)
            Thread.sleep(forTimeInterval: 2.5)
            ProcessTree.signal(root: pid, SIGKILL)
        }
    }
}

enum ProcessTree {
    /// Sends `sig` to `root` and all of its descendants (children first).
    static func signal(root: Int32, _ sig: Int32) {
        var all: [Int32] = []
        var frontier = [root]
        while let next = frontier.popLast() {
            let kids = children(of: next)
            all.append(contentsOf: kids)
            frontier.append(contentsOf: kids)
        }
        for pid in all.reversed() { kill(pid, sig) }
        kill(root, sig)
    }

    /// What's running under `pid`, as short command lines (for the log: what was holding the engine open). Never includes secrets from the
    /// environment, only the commands, and each is cut short.
    static func describeDescendants(of pid: Int32, limit: Int = 12) -> String {
        var all: [Int32] = []
        var frontier = [pid]
        while let next = frontier.popLast() {
            let kids = children(of: next)
            all.append(contentsOf: kids)
            frontier.append(contentsOf: kids)
        }
        guard !all.isEmpty else { return "no child processes" }
        let lines: [String] = all.sorted().prefix(limit).map { child in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-o", "command=", "-p", String(child)]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return "\(child)" }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let cmd = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(child): \(String(cmd.prefix(110)))"
        }
        return lines.joined(separator: " | ") + (all.count > limit ? " | +\(all.count - limit) more" : "")
    }

    static func children(of pid: Int32) -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(pid)]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// Passes events through until the run is decided, then drops anything late.
final class EmitGate: @unchecked Sendable {
    private let lock = NSLock()
    private let emit: (RunEvent) -> Void
    private var closed = false
    private var terminal = false
    private var engineError: String?

    init(emit: @escaping (RunEvent) -> Void) { self.emit = emit }

    func offer(_ event: RunEvent) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, !terminal else { return }
        switch event {
        case .engineError(let message):
            engineError = message
        case .finished:
            terminal = true
            emit(event)
        default:
            emit(event)
        }
    }

    /// The final result has been passed on.
    var isTerminal: Bool { lock.lock(); defer { lock.unlock() }; return terminal }

    /// Stops passing events on; returns whether the run already finished and any engine error.
    func close() -> (Bool, String?) {
        lock.lock(); defer { lock.unlock() }
        closed = true
        return (terminal, engineError)
    }
}

final class LockedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit { data = data.suffix(limit) }
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
