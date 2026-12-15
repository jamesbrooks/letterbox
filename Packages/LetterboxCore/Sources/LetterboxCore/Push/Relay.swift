import Foundation

/// Which APNs servers a build's device token belongs to.
public enum APNsEnvironment: String, Sendable {
    case sandbox, production
}

public enum RelayError: Error, Equatable {
    case unauthorized
    case refused(status: Int)
    case unavailable(status: Int)
    case badResponse
}

/// The push relay's `/register` endpoint: stores this phone's device token and answers the unified unread count.
public struct RelayClient: Sendable {
    public let baseURL: URL
    private let transport: any HTTPTransport

    public init(baseURL: URL, transport: any HTTPTransport) {
        self.baseURL = baseURL
        self.transport = transport
    }

    public func register(token: String, environment: APNsEnvironment, secret: String) async throws -> Int {
        var request = URLRequest(url: baseURL.appending(path: "register"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["token": token.lowercased(), "environment": environment.rawValue], options: [.sortedKeys])
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200 ..< 300:
            struct Answer: Decodable { var badge: Int }
            guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw RelayError.badResponse }
            return answer.badge
        case 401, 403: throw RelayError.unauthorized
        case 429, 500...: throw RelayError.unavailable(status: response.statusCode)
        default: throw RelayError.refused(status: response.statusCode)
        }
    }
}

/// Sends the device token to the relay, retrying quietly with backoff until it lands or the relay refuses it.
public actor RelayRegistrar {
    public enum State: Equatable, Sendable {
        case idle
        case needsSecret
        case registering
        case registered(badge: Int)
        case retrying(attempts: Int, problem: String?)
        case wrongSecret
        case failed(String)

        /// What the banner shows, if anything.
        public var problem: String? {
            switch self {
            case .wrongSecret: "The push relay refused its secret. Enter it again in Settings."
            case .failed(let message): message
            case .retrying(_, let problem): problem
            default: nil
            }
        }
    }

    public struct Timing: Sendable {
        public var firstBackoff: TimeInterval = 2
        public var maxBackoff: TimeInterval = 300
        /// Failures in a row, not counting being offline, before the retrying shows as a problem.
        public var quietFailures = 5

        public init() {}
    }

    private let client: RelayClient
    private let environment: APNsEnvironment
    private let secret: @Sendable () -> String?
    private let timing: Timing
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let report: @Sendable (State) -> Void
    private var generation = 0
    public private(set) var state = State.idle

    public init(client: RelayClient, environment: APNsEnvironment, secret: @escaping @Sendable () -> String?, timing: Timing = Timing(), sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }, report: @escaping @Sendable (State) -> Void) {
        self.client = client
        self.environment = environment
        self.secret = secret
        self.timing = timing
        self.sleep = sleep
        self.report = report
    }

    /// Registers `token` (hex), superseding any registration still retrying; returns once it succeeds, stops or is superseded.
    @discardableResult
    public func register(token: String) async -> State {
        generation += 1
        let current = generation
        var attempts = 0
        var failures = 0
        while generation == current {
            guard let secret = secret(), !secret.isEmpty else { return set(.needsSecret) }
            if attempts == 0 { set(.registering) }
            attempts += 1
            do {
                let badge = try await client.register(token: token, environment: environment, secret: secret)
                guard generation == current else { break }
                Log.push.info("Registered with the push relay (\(self.environment.rawValue, privacy: .public))")
                return set(.registered(badge: badge))
            } catch RelayError.unauthorized {
                guard generation == current else { break }
                Log.push.error("The push relay refused the secret")
                return set(.wrongSecret)
            } catch RelayError.refused(let status) {
                guard generation == current else { break }
                Log.push.error("The push relay refused the registration (\(status))")
                return set(.failed("The push relay refused this iPhone's registration (HTTP \(status))."))
            } catch is CancellationError {
                break
            } catch {
                guard generation == current else { break }
                if !error.isOffline { failures += 1 }
                let problem = failures >= timing.quietFailures ? "Can't register with the push relay: \(Self.describe(error)). Still trying." : nil
                Log.push.info("Relay registration failed (\(attempts)): \(Self.describe(error), privacy: .public)")
                set(.retrying(attempts: attempts, problem: problem))
                do {
                    try await sleep(backoff(attempts))
                } catch {
                    break
                }
            }
        }
        return state
    }

    public func backoff(_ attempts: Int) -> TimeInterval {
        min(timing.firstBackoff * pow(2, Double(max(attempts - 1, 0))), timing.maxBackoff)
    }

    @discardableResult
    private func set(_ state: State) -> State {
        if state != self.state {
            self.state = state
            report(state)
        }
        return state
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case RelayError.unavailable(let status): "HTTP \(status)"
        case RelayError.badResponse: "an unexpected answer"
        default: error.localizedDescription
        }
    }
}

extension Data {
    /// A device token as APNs and the relay expect it: lowercase hex.
    public var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - Secret

/// Where the relay's register secret is kept: the Keychain, never config.toml.
public protocol RelaySecretStore: Sendable {
    func secret() throws -> String?
    func setSecret(_ secret: String) throws
    func removeSecret() throws
}

public struct KeychainRelaySecretStore: RelaySecretStore {
    public static let service = "net.jamesbrooks.letterbox.relay"
    private let store = KeychainTokenStore(service: service, label: "Letterbox push relay")
    private let account = "register"

    public init() {}

    public func secret() throws -> String? { try store.refreshToken(for: account) }
    public func setSecret(_ secret: String) throws { try store.setRefreshToken(secret, for: account) }
    public func removeSecret() throws { try store.removeRefreshToken(for: account) }
}

public final class MemoryRelaySecretStore: RelaySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    public init(_ secret: String? = nil) {
        value = secret
    }

    public func secret() throws -> String? { lock.withLock { value } }
    public func setSecret(_ secret: String) throws { lock.withLock { value = secret } }
    public func removeSecret() throws { lock.withLock { value = nil } }
}
