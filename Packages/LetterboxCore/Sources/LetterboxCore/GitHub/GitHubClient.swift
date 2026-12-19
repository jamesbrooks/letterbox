import Foundation

/// Runs the GitHub CLI and returns what it printed; the only command allowed is `gh api -X GET <path>`.
public protocol GHRunner: Sendable {
    func run(_ arguments: [String]) async throws -> Data
}

/// The `gh` token can write, so every command is built and checked here.
public enum GHCommand {
    public static func get(_ path: String) throws -> [String] {
        let arguments = ["api", "-X", "GET", path]
        try check(arguments)
        return arguments
    }

    /// Refuses anything but `api -X GET` and one plain path: no fields, no input, no other method.
    public static func check(_ arguments: [String]) throws {
        guard arguments.count == 4, arguments[0] == "api", arguments[1] == "-X", arguments[2] == "GET" else {
            throw LiveStateError.unavailable("Letterbox only reads from GitHub")
        }
        let path = arguments[3]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./?=&"))
        guard !path.isEmpty, !path.hasPrefix("-"), !path.contains(".."), path.unicodeScalars.allSatisfy(allowed.contains) else {
            throw LiveStateError.unavailable("Letterbox only reads from GitHub")
        }
    }
}

/// Reads GitHub's REST API with a read-only token over HTTPS; GET only, same paths as the `gh` route.
struct GitHubREST: Sendable {
    static let base = URL(string: "https://api.github.com/")!
    let transport: any HTTPTransport
    let token: String

    func get(_ path: String) async throws -> Data {
        _ = try GHCommand.get(path)
        guard let url = URL(string: path, relativeTo: Self.base) else { throw LiveStateError.failed("Bad GitHub path") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Letterbox", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200..<300: return data
        case 401: throw LiveStateError.unavailable("GitHub turned the token down. Check github.token in config.toml")
        default: throw LiveStateError.failed("GitHub answered \(response.statusCode)")
        }
    }
}

/// Reads pull requests through the REST API with a config token or through `gh api`, GET only either way.
public actor GitHubClient {
    private let read: @Sendable (String) async throws -> Data
    private var login: String?

    public init(runner: any GHRunner) {
        read = { path in try await runner.run(try GHCommand.get(path)) }
    }

    public init(transport: any HTTPTransport, token: String) {
        let rest = GitHubREST(transport: transport, token: token)
        read = { path in try await rest.get(path) }
    }

    public func pullRequest(_ target: LiveTarget, now: Date) async throws -> LivePullRequest {
        let me = await myLogin()
        let base = "repos/\(target.repo)/pulls/\(target.number)"
        let pr: PR = try await get(base)
        let reviews: [Review] = try await get(base + "/reviews?per_page=100")
        // A token without status or checks access still shows the rest.
        let status: CombinedStatus = (try? await get("repos/\(target.repo)/commits/\(pr.head.sha)/status")) ?? CombinedStatus(totalCount: 0, statuses: [])
        let checks: CheckRuns = (try? await get("repos/\(target.repo)/commits/\(pr.head.sha)/check-runs?per_page=100")) ?? CheckRuns(checkRuns: [])
        return Self.live(pr, reviews: reviews, status: status, checks: checks, me: me, now: now)
    }

    /// The signed-in login, kept once known; nil leaves "you" to the email rules.
    private func myLogin() async -> String? {
        if let login { return login }
        login = (try? await get("user") as User)?.login
        return login
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let data = try await read(path)
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(T.self, from: data)
        } catch {
            throw LiveStateError.failed("Couldn't read GitHub's answer")
        }
    }

    static func live(_ pr: PR, reviews: [Review], status: CombinedStatus, checks: CheckRuns, me: String?, now: Date) -> LivePullRequest {
        let isMe = { (login: String) in me.map { $0.caseInsensitiveCompare(login) == .orderedSame } ?? false }
        let state: LensState = pr.mergedAt != nil || pr.merged == true ? .merged : pr.state == "closed" ? .declined : .open
        var latest: [String: LivePullRequest.Reviewer.Verdict] = [:]
        var order: [String] = []
        for review in reviews {
            guard let login = review.user?.login, login.caseInsensitiveCompare(pr.user.login) != .orderedSame else { continue }
            if !order.contains(login) { order.append(login) }
            switch review.state {
            case "APPROVED": latest[login] = .approved
            case "CHANGES_REQUESTED": latest[login] = .changesRequested
            case "DISMISSED": latest[login] = LivePullRequest.Reviewer.Verdict.none
            default: if latest[login] == nil { latest[login] = LivePullRequest.Reviewer.Verdict.none }
            }
        }
        let pending = (pr.requestedReviewers ?? []).map(\.login)
        var reviewers = pending.map { LivePullRequest.Reviewer(name: $0, verdict: .none, requested: true, isMe: isMe($0)) }
        for login in order where !pending.contains(login) {
            reviewers.append(LivePullRequest.Reviewer(name: login, verdict: latest[login] ?? .none, requested: true, isMe: isMe(login)))
        }
        var builds: [LivePullRequest.Build] = []
        if status.totalCount > 0 {
            builds += status.statuses.map { $0.state == "success" ? .passed : $0.state == "pending" ? .running : .failed }
        }
        builds += checks.checkRuns.map { run in
            guard run.status == "completed" else { return .running }
            return ["success", "neutral", "skipped"].contains(run.conclusion ?? "") ? .passed : .failed
        }
        let mergeable: LivePullRequest.Mergeable? = switch pr.mergeableState {
        case "dirty": .conflict
        case "behind": .behind
        case "blocked": .blocked
        case "clean", "unstable", "has_hooks": pr.mergeable == true ? .clean : nil
        default: nil
        }
        return LivePullRequest(
            state: state, isDraft: pr.draft ?? false, author: pr.user.login, authorIsMe: isMe(pr.user.login),
            source: pr.head.ref, destination: pr.base.ref, reviewers: reviewers, build: .combine(builds),
            mergeable: state == .open ? mergeable : nil, closedBy: state == .merged ? pr.mergedBy?.login : nil, fetched: now
        )
    }

    struct User: Decodable {
        var login: String
    }

    struct Ref: Decodable {
        var ref: String
        var sha: String
    }

    struct PR: Decodable {
        var state: String
        var draft: Bool?
        var merged: Bool?
        var mergedAt: String?
        var mergeable: Bool?
        var mergeableState: String?
        var user: User
        var mergedBy: User?
        var head: Ref
        var base: Ref
        var requestedReviewers: [User]?
    }

    struct Review: Decodable {
        var user: User?
        var state: String
    }

    struct CombinedStatus: Decodable {
        struct Status: Decodable { var state: String }
        var totalCount: Int
        var statuses: [Status]
    }

    struct CheckRuns: Decodable {
        struct Run: Decodable {
            var status: String
            var conclusion: String?
        }
        var checkRuns: [Run]
    }
}

#if os(macOS)
/// Runs the real `gh` from wherever it's installed; GUI apps don't get the shell's PATH.
public final class ProcessGHRunner: GHRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var located: URL??
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 20) {
        self.timeout = timeout
    }

    public func run(_ arguments: [String]) async throws -> Data {
        try GHCommand.check(arguments)
        guard let gh = locate() else { throw LiveStateError.unavailable("GitHub CLI (gh) isn't installed, so this shows what the emails say") }
        let timeout = timeout
        let (status, out, err) = try await Task.detached { try Self.launch(gh, arguments, timeout: timeout) }.value
        guard status == 0 else {
            let message = String(decoding: err, as: UTF8.self)
            if message.contains("gh auth login") || message.localizedCaseInsensitiveContains("not logged in") {
                throw LiveStateError.unavailable("GitHub CLI (gh) isn't logged in, so this shows what the emails say")
            }
            throw LiveStateError.failed(message.split(separator: "\n").first.map(String.init) ?? "gh failed")
        }
        return out
    }

    private func locate() -> URL? {
        lock.withLock {
            if let located { return located }
            let found = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:)) ?? Self.fromLoginShell()
            located = .some(found)
            return found
        }
    }

    private static func fromLoginShell() -> URL? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let (status, out, _) = try? launch(URL(fileURLWithPath: shell), ["-lc", "command -v gh"], timeout: 5), status == 0 else { return nil }
        let path = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    private static func launch(_ executable: URL, _ arguments: [String], timeout: TimeInterval) throws -> (Int32, Data, Data) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["NO_COLOR"] = "1"
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let group = DispatchGroup()
        let errData = Locked(Data())
        group.enter()
        DispatchQueue.global().async {
            errData.withLock { $0 = err.fileHandleForReading.readDataToEndOfFile() }
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        timer.cancel()
        return (process.terminationStatus, outData, errData.withLock { $0 })
    }
}
#endif
