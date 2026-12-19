#if os(macOS)
import Foundation

/// Why a Claude call gave no answer, with a short reason the UI can show.
public enum AIError: Error, Equatable, Sendable {
    case disabled
    case missingCLI
    case loggedOut
    case timedOut
    case overDailyLimit(Int)
    case badOutput(String)
    case failed(String)

    public var reason: String {
        switch self {
        case .disabled: "Claude is turned off in config.toml"
        case .missingCLI: "Claude Code isn't installed, or ai.claude_path is wrong"
        case .loggedOut: "Claude Code isn't logged in; run claude in Terminal to log in"
        case .timedOut: "Claude took too long to answer"
        case .overDailyLimit(let limit): "Today's limit of \(limit) Claude calls is used up"
        case .badOutput: "Couldn't read Claude's answer"
        case .failed(let message): message.isEmpty ? "Claude couldn't answer" : message
        }
    }
}

/// One call to the CLI: the prompt goes on stdin, the schema and system prompt as flags.
public struct ClaudeRequest: Sendable, Equatable {
    public var prompt: String
    public var schema: String
    public var system: String
    public var model: String
    public var effort: String
    public var claudePath: String?
    public var timeout: TimeInterval
}

/// Runs `claude -p` and returns its raw stdout; tests pass a fake.
public protocol ClaudeCLI: ClaudeCLIProvider {
    func call(_ request: ClaudeRequest) async throws -> Data
}

/// Quick Claude calls: at most two at once, a daily limit, answers cached by task and key.
public actor ClaudeRunner {
    let cli: any ClaudeCLI
    let cache: MailCache
    let settings: @Sendable () -> AppConfig.AI
    let now: @Sendable () -> Date
    let calendar: Calendar
    var timeout: TimeInterval = 20
    private let maxRunning = 2
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(cli: any ClaudeCLI, cache: MailCache, settings: @escaping @Sendable () -> AppConfig.AI, now: @escaping @Sendable () -> Date = { .now }, calendar: Calendar = .current) {
        self.cli = cli
        self.cache = cache
        self.settings = settings
        self.now = now
        self.calendar = calendar
    }

    /// Asks once and returns the `structured_output` JSON.
    public func run(prompt: String, schema: String, system: String) async throws -> Data {
        let settings = settings()
        guard settings.enabled else { throw AIError.disabled }
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard try cache.takeAICall(on: day(), limit: settings.dailyLimit) else { throw AIError.overDailyLimit(settings.dailyLimit) }
        let request = ClaudeRequest(prompt: prompt, schema: schema, system: system, model: settings.model, effort: settings.effort, claudePath: settings.claudePath, timeout: timeout)
        let started = now()
        let output = try await cli.call(request)
        let answer = try Self.structuredOutput(from: output)
        Log.ui.debug("claude answered in \(Int(self.now().timeIntervalSince(started) * 1000)) ms")
        return answer
    }

    /// The stored answer for this task and key, else a new one, stored.
    public func cached(task: String, key: String, prompt: @Sendable () async throws -> String, schema: String, system: String) async throws -> Data {
        if let stored = try cache.aiResult(task: task, key: key) { return stored }
        let answer = try await run(prompt: try await prompt(), schema: schema, system: system)
        try cache.storeAIResult(answer, task: task, key: key, now: now())
        return answer
    }

    public func storedAnswer(task: String, key: String) throws -> Data? {
        try cache.aiResult(task: task, key: key)
    }

    public func callsToday() throws -> Int {
        try cache.aiCalls(on: day())
    }

    func setTimeout(_ timeout: TimeInterval) {
        self.timeout = timeout
    }

    private func day() -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: now())
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func acquire() async {
        if running < maxRunning {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }

    /// Picks the answer out of `--output-format json`: one result object, or an array of events whose last result counts.
    public static func structuredOutput(from data: Data) throws -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            let text = String(decoding: data, as: UTF8.self)
            if text.localizedCaseInsensitiveContains("not logged in") { throw AIError.loggedOut }
            throw AIError.badOutput("not JSON")
        }
        let result: [String: Any]?
        if let object = json as? [String: Any] {
            result = object
        } else if let events = json as? [[String: Any]] {
            result = events.last { $0["type"] as? String == "result" } ?? events.last
        } else {
            result = nil
        }
        guard let result else { throw AIError.badOutput("no result") }
        let message = (result["result"] as? String) ?? ""
        if result["is_error"] as? Bool == true || (result["subtype"] as? String).map({ $0.hasPrefix("error") }) == true {
            if message.localizedCaseInsensitiveContains("not logged in") || message.localizedCaseInsensitiveContains("/login") { throw AIError.loggedOut }
            throw AIError.failed(message.split(separator: "\n").first.map(String.init) ?? "")
        }
        guard let output = result["structured_output"], JSONSerialization.isValidJSONObject(output) else { throw AIError.badOutput("no structured_output") }
        return try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
    }
}
#endif
