import Foundation

public struct CLIUsageError: Error, Equatable, LocalizedError {
    public var problem: String
    public var errorDescription: String? { "\(problem) Run letterbox help for the commands." }
}

public enum CLIArguments {
    public enum Command: Equatable, Sendable {
        case accounts
        case search(query: String, account: String?, limit: Int, remote: Bool)
        case show(String, html: Bool)
        case thread(String)
        case attachment(String, part: String?, out: String)
        case help
    }

    public static let help = """
        letterbox reads your mail. It can't send, change or delete anything.

        letterbox accounts
        letterbox search <query> [--account ID] [--limit N] [--remote]
        letterbox show <account/messageID> [--html]
        letterbox thread <account/threadID>
        letterbox attachment <account/messageID> [--part ID] [--out DIR]
        letterbox help

        search looks in the recent mail Letterbox keeps on this Mac. --remote searches everything.
        It covers every account unless you pass --account. --limit is for each account: 20 by
        default, 100 at most. "more": true means some account, listed in moreIn, has more results.
        In each result, message is one message of the thread and matchedMessage is the one that matched.

        Gmail's search operators work:
          letterbox search "from:sam@example.net subject:invoice has:attachment" --remote
          letterbox search '"site visit" OR inspection after:2026/09/01' --account work --remote
          letterbox search "to:billing@example.com newer_than:14d" --limit 50

        Put -- before a query that starts with a dash.
        Results are JSON on stdout. Errors are JSON on stderr, with exit code 1, or 2 for bad usage.
        """

    private static let valueFlags: [String: Set<String>] = ["search": ["--account", "--limit"], "attachment": ["--part", "--out"]]
    private static let switches: [String: Set<String>] = ["search": ["--remote"], "show": ["--html"]]

    public static func parse(_ arguments: [String]) throws -> Command {
        guard let name = arguments.first else { throw CLIUsageError(problem: "No command given.") }
        if ["help", "--help", "-h"].contains(name) { return .help }
        guard ["accounts", "search", "show", "thread", "attachment"].contains(name) else { throw CLIUsageError(problem: "Unknown command \(name).") }

        var words: [String] = []
        var values: [String: String] = [:]
        var on: Set<String> = []
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            if argument == "--" {
                words += rest
                break
            } else if argument == "--help" || argument == "-h" {
                return .help
            } else if valueFlags[name]?.contains(argument) == true {
                guard let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { throw CLIUsageError(problem: "\(argument) needs a value.") }
                values[argument] = value
            } else if switches[name]?.contains(argument) == true {
                on.insert(argument)
            } else if argument.hasPrefix("-") {
                throw CLIUsageError(problem: "\(name) has no option \(argument).")
            } else {
                words.append(argument)
            }
        }

        switch name {
        case "accounts":
            guard words.isEmpty else { throw CLIUsageError(problem: "accounts takes no arguments.") }
            return .accounts
        case "search":
            let query = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw CLIUsageError(problem: "search needs a query.") }
            var limit = 20
            if let text = values["--limit"] {
                guard let number = Int(text), number > 0 else { throw CLIUsageError(problem: "--limit needs a number from 1 to 100.") }
                limit = min(number, 100)
            }
            return .search(query: query, account: values["--account"], limit: limit, remote: on.contains("--remote"))
        default:
            guard words.count == 1 else { throw CLIUsageError(problem: "\(name) needs one reference, such as personal/18c1.") }
            switch name {
            case "show": return .show(words[0], html: on.contains("--html"))
            case "thread": return .thread(words[0])
            default: return .attachment(words[0], part: values["--part"], out: values["--out"] ?? ".")
            }
        }
    }
}

public enum CLIFailure {
    public static func text(_ error: any Error) -> String {
        switch error {
        case CacheAccessError.missing: "Letterbox has no mail on this Mac yet. Open Letterbox and sign in."
        case CacheAccessError.differentVersion: "Letterbox's cache is from a different version than this command. Run scripts/release.sh in the Letterbox repo."
        case AuthError.signInRequired: "This account needs signing in again. Open Letterbox and sign in."
        case AuthError.notConfigured: "Letterbox isn't installed in /Applications, or that copy has no Google client ID."
        case let error as KeychainError: "The Keychain didn't let letterbox read this account's sign-in (\(error.status)). If macOS asked, run it again and allow access. In a sandbox, run it outside the sandbox."
        case let error as ConfigError: error.description
        case let error where error.isOffline: "Couldn't reach the mail server. This Mac may be offline."
        default: error.localizedDescription
        }
    }
}
