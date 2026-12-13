import Foundation

/// Turns `claude -p --output-format stream-json --verbose --include-partial-messages` lines into RunEvents.
///
/// Verified against Claude Code 2.1.x output:
/// - `{"type":"system","subtype":"init","session_id":…}`
/// - `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":…}}}`
/// - `{"type":"assistant","message":{"id":…,"content":[{"type":"tool_use","id","name","input"} | {"type":"text"}]}}`
/// - `{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id","content","is_error"}]}}`
/// - `{"type":"result","subtype":"success","is_error":false,"result":…,"session_id":…,"total_cost_usd":…}`
/// Events from sub-agents (non-null `parent_tool_use_id`) are skipped; their parent step covers them.
public final class ClaudeStreamParser: StreamParser {
    private var messagesWithDeltas = Set<String>()
    private var currentMessageId: String?
    private var announcedSession = false
    private let todos = TodoTracker()
    private var contextUsed = 0
    public private(set) var isComplete = false
    public private(set) var lastError: String?
    /// The raw result line when the engine said it succeeded but wrote no text (for the log).
    public private(set) var blankResultLine: String?
    /// The apps (MCP servers) Claude Code reported at start, with their status ("connected", "failed", "needs-auth"…).
    public private(set) var mcpServers: [MCPServerStatus] = []

    public init() {}

    public func parse(line: String) -> [RunEvent] {
        guard let obj = jsonObject(line), let type = obj["type"] as? String else { return [] }
        if let parent = obj["parent_tool_use_id"], !(parent is NSNull) { return [] }

        switch type {
        case "system":
            if obj["subtype"] as? String == "init", let list = obj["mcp_servers"] as? [[String: Any]] {
                mcpServers = list.compactMap { item in
                    guard let name = item["name"] as? String else { return nil }
                    return MCPServerStatus(name: name, status: (item["status"] as? String) ?? "unknown")
                }
            }
            if obj["subtype"] as? String == "init", let sid = obj["session_id"] as? String, !announcedSession {
                announcedSession = true
                return [.sessionStarted(sid)]
            }
            if obj["subtype"] as? String == "compact_boundary" {
                // {"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":…}}
                let meta = (obj["compact_metadata"] ?? obj["compactMetadata"]) as? [String: Any] ?? [:]
                func number(_ keys: String...) -> Int? { keys.lazy.compactMap { (meta[$0] as? NSNumber)?.intValue }.first }
                let after = number("post_tokens", "postTokens")
                contextUsed = after ?? 0   // so the next call's size is reported even if it matches the old one
                return [.compacted(ContextCompaction(engine: .claude, trigger: (meta["trigger"] as? String) == "manual" ? .manual : .auto,
                                                     tokensBefore: number("pre_tokens", "preTokens"), tokensAfter: after))]
            }
            return []

        case "stream_event":
            guard let event = obj["event"] as? [String: Any], let etype = event["type"] as? String else { return [] }
            if etype == "message_start" {
                currentMessageId = (event["message"] as? [String: Any])?["id"] as? String
                return []
            }
            if etype == "content_block_delta",
               let delta = event["delta"] as? [String: Any],
               delta["type"] as? String == "text_delta",
               let text = delta["text"] as? String, !text.isEmpty {
                if let id = (obj["api_message_id"] as? String) ?? currentMessageId {
                    messagesWithDeltas.insert(id)
                }
                return [.textDelta(text)]
            }
            return []

        case "assistant":
            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            let messageId = message["id"] as? String
            var events: [RunEvent] = []
            // Each model call reports its input: that is how full the context is now.
            if let u = message["usage"] as? [String: Any] {
                let used = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .reduce(0) { $0 + ((u[$1] as? NSNumber)?.intValue ?? 0) }
                if used > 0, used != contextUsed {
                    contextUsed = used
                    events.append(.context(ContextUsage(engine: .claude, used: used)))
                }
            }
            for block in content {
                switch block["type"] as? String {
                case "tool_use":
                    let id = block["id"] as? String ?? UUID().uuidString
                    let name = block["name"] as? String ?? "tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    events.append(.stepStarted(
                        id: id, tool: name,
                        title: ToolSummary.title(tool: name, input: input),
                        detail: ToolSummary.pretty(input)
                    ))
                    if todos.toolUse(name: name, id: id, input: input) { events.append(.todos(todos.items)) }
                case "text":
                    // Only used when the text wasn't already streamed as deltas.
                    if let text = block["text"] as? String, !text.isEmpty,
                       messageId.map({ !messagesWithDeltas.contains($0) }) ?? true {
                        events.append(.text(text))
                    }
                default:
                    break
                }
            }
            return events

        case "user":
            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            var events: [RunEvent] = []
            for block in content {
                guard block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String else { continue }
                let failed = block["is_error"] as? Bool ?? false
                let text = Self.resultText(block["content"])
                events.append(.stepFinished(id: id, output: ToolSummary.clip(text), failed: failed))
                if !failed, todos.toolResult(id: id, text: text) { events.append(.todos(todos.items)) }
            }
            return events

        case "rate_limit_event":
            guard let info = obj["rate_limit_info"] as? [String: Any] else { return [] }
            var windows: [UsageWindow] = []
            if let unified = info["unifiedWindows"] as? [String: Any] {
                for (name, value) in unified.sorted(by: { $0.key < $1.key }) {
                    guard let w = value as? [String: Any], let u = (w["utilization"] as? NSNumber)?.doubleValue else { continue }
                    let resets = (w["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                    windows.append(UsageWindow(name: name, utilization: u, resetsAt: resets))
                }
            } else if let name = info["rateLimitType"] as? String, let u = (info["utilization"] as? NSNumber)?.doubleValue {
                let resets = (info["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                windows.append(UsageWindow(name: name, utilization: u, resetsAt: resets))
            }
            return windows.isEmpty ? [] : [.usage(UsageReport(engine: .claude, windows: windows))]

        case "result":
            isComplete = true
            var events: [RunEvent] = []
            if let cost = obj["total_cost_usd"] as? Double { events.append(.cost(cost)) }
            if let models = obj["modelUsage"] as? [String: Any],
               let window = models.values.compactMap({ (($0 as? [String: Any])?["contextWindow"] as? NSNumber)?.intValue }).max(),
               window > 0, contextUsed > 0 {
                events.append(.context(ContextUsage(engine: .claude, used: contextUsed, window: window)))
            }
            let isError = obj["is_error"] as? Bool ?? false
            let subtype = obj["subtype"] as? String ?? ""
            if !isError && subtype == "success" {
                if ((obj["result"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blankResultLine = line }
                events.append(.finished(resultText: Self.finishText(obj)))
            } else {
                var message = (obj["result"] as? String) ?? ""
                if message.isEmpty, let errors = obj["errors"] as? [String] { message = errors.joined(separator: "\n") }
                if message.isEmpty { message = "Claude Code stopped (\(subtype.isEmpty ? "error" : subtype))." }
                lastError = message
                events.append(.engineError(message))
            }
            return events

        default:
            return []
        }
    }

    /// The result's text, or when it has none, why: a reply that hit its length limit, was declined, ended while waiting on a tool, or had
    /// tool requests denied used to end as an empty bubble. (`MessageBuilder` only uses this when the reply has no text of its own.)
    static func finishText(_ obj: [String: Any]) -> String? {
        let text = (obj["result"] as? String) ?? ""
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        var reasons: [String] = []
        if let denials = obj["permission_denials"] as? [[String: Any]], !denials.isEmpty {
            let names = Array(Set(denials.compactMap { $0["tool_name"] as? String })).sorted()
            reasons.append("\(denials.count) tool request\(denials.count == 1 ? " was" : "s were") refused" + (names.isEmpty ? "" : " (\(names.prefix(4).joined(separator: ", ")))") + ", so there was nothing to say.")
        }
        if (obj["num_turns"] as? NSNumber)?.intValue == 0 {
            reasons.append("Claude Code ended without doing any work (0 turns): it may have been busy with this conversation in another run. Send it again.")
        }
        switch obj["stop_reason"] as? String {
        case "max_tokens": reasons.append("The reply hit its length limit before any text.")
        case "refusal": reasons.append("Claude declined to answer.")
        case "tool_use": reasons.append("The turn ended while it was still waiting on a tool.")
        case "pause_turn": reasons.append("The turn was paused before it wrote anything.")
        default: break
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: " ")
    }

    static func resultText(_ content: Any?) -> String? {
        if let s = content as? String { return s }
        if let blocks = content as? [[String: Any]] {
            let texts = blocks.compactMap { $0["text"] as? String }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        }
        return nil
    }
}

public protocol StreamParser: AnyObject {
    func parse(line: String) -> [RunEvent]
    /// True once the engine reported the end of its turn (success or failure).
    var isComplete: Bool { get }
    /// The last error text the engine reported, used if the process exits unexpectedly.
    var lastError: String? { get }
    /// The engine's result line when it reported success with no text.
    var blankResultLine: String? { get }
    var mcpServers: [MCPServerStatus] { get }
}

extension StreamParser {
    public var blankResultLine: String? { nil }
    public var mcpServers: [MCPServerStatus] { [] }
}

/// One app the engine tried to start for a run, and how it went.
public struct MCPServerStatus: Equatable, Sendable {
    public var name: String
    public var status: String
    public init(name: String, status: String) { self.name = name; self.status = status }
    public var isUp: Bool { status.lowercased() == "connected" }
    /// Apps that start later or need nothing from us are not failures; these are.
    public var failed: Bool { ["failed", "error", "needs-auth", "needs_auth", "disabled"].contains(status.lowercased()) }
    /// A plain line for the chat.
    public var note: String {
        switch status.lowercased() {
        case "needs-auth", "needs_auth": return "\(name) needs signing in again, so its tools aren't available this message."
        case "disabled": return "\(name) is switched off for this run, so its tools aren't available."
        default: return "\(name) didn't start (\(status)), so its tools aren't available this message."
        }
    }
}
