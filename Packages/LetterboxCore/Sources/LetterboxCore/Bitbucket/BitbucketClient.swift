import Foundation

/// Reads pull requests from Bitbucket Cloud's REST API with a read-only token; GET only.
public struct BitbucketClient: Sendable {
    let transport: any HTTPTransport
    let credentials: any BitbucketCredentialStore
    /// Where the token came from, for the notice when it's missing or turned down.
    let fromConfig: Bool
    static let base = URL(string: "https://api.bitbucket.org/2.0/repositories/")!

    public init(transport: any HTTPTransport, credentials: any BitbucketCredentialStore, fromConfig: Bool = false) {
        self.transport = transport
        self.credentials = credentials
        self.fromConfig = fromConfig
    }

    public func pullRequest(_ target: LiveTarget, me: LensIdentity, now: Date) async throws -> LivePullRequest {
        let login: BitbucketCredentials?
        do {
            login = try credentials.credentials()
        } catch {
            throw LiveStateError.unavailable("Letterbox couldn't read the Bitbucket token from the Keychain")
        }
        guard let login else { throw LiveStateError.unavailable("No Bitbucket token. Add one in Settings to see live state") }
        let path = "\(target.repo)/pullrequests/\(target.number)"
        let pr: PR = try await get(path, login)
        let statuses: Page<Status> = try await get(path + "/statuses?pagelen=50", login)
        return Self.live(pr, statuses: statuses.values, me: me, now: now)
    }

    private func get<T: Decodable>(_ path: String, _ login: BitbucketCredentials) async throws -> T {
        guard let url = URL(string: path, relativeTo: Self.base) else { throw LiveStateError.failed("Bad Bitbucket path") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Basic " + Data("\(login.username):\(login.token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200..<300: break
        case 401, 403: throw LiveStateError.unavailable(fromConfig ? "Bitbucket turned the token down. Check bitbucket.token in config.toml" : "Bitbucket turned the token down. Check it in Settings")
        default: throw LiveStateError.failed("Bitbucket answered \(response.statusCode)")
        }
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(T.self, from: data)
        } catch {
            throw LiveStateError.failed("Couldn't read Bitbucket's answer")
        }
    }

    static func live(_ pr: PR, statuses: [Status], me: LensIdentity, now: Date) -> LivePullRequest {
        let state: LensState = switch pr.state.uppercased() {
        case "MERGED": .merged
        case "DECLINED", "SUPERSEDED": .declined
        default: .open
        }
        let reviewers = pr.participants.filter { $0.role == "REVIEWER" || $0.approved || $0.state == "changes_requested" }.map { participant in
            LivePullRequest.Reviewer(
                name: participant.user.displayName,
                verdict: participant.approved ? .approved : participant.state == "changes_requested" ? .changesRequested : .none,
                requested: participant.role == "REVIEWER",
                isMe: me.isMe(participant.user.displayName)
            )
        }
        return LivePullRequest(
            state: state, isDraft: pr.draft ?? false, author: pr.author.displayName, authorIsMe: me.isMe(pr.author.displayName),
            source: pr.source.branch.name, destination: pr.destination.branch.name, reviewers: reviewers,
            build: build(statuses.map(\.state)), mergeable: nil, closedBy: state.isDone ? pr.closedBy?.displayName : nil, fetched: now
        )
    }

    static func build(_ states: [String]) -> LivePullRequest.Build? {
        LivePullRequest.Build.combine(states.map { state in
            switch state.uppercased() {
            case "FAILED", "STOPPED": .failed
            case "INPROGRESS": .running
            default: .passed
            }
        })
    }

    struct User: Decodable {
        var displayName: String
    }

    struct Branch: Decodable {
        struct Name: Decodable { var name: String }
        var branch: Name
    }

    struct Participant: Decodable {
        var user: User
        var role: String
        var approved: Bool
        var state: String?
    }

    struct PR: Decodable {
        var state: String
        var draft: Bool?
        var author: User
        var source: Branch
        var destination: Branch
        var participants: [Participant]
        var closedBy: User?
    }

    struct Status: Decodable {
        var state: String
    }

    struct Page<T: Decodable>: Decodable {
        var values: [T]
    }
}
