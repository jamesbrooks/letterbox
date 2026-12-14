import Foundation

/// Names of the Pub/Sub resources Letterbox uses in the personal Google Cloud project.
public struct PushResources: Equatable, Sendable {
    public static let topicID = "letterbox-gmail"
    public static let subscriptionID = "letterbox-mac"
    public static let gmailPublisher = "serviceAccount:gmail-api-push@system.gserviceaccount.com"
    public static let publisherRole = "roles/pubsub.publisher"

    public var project: String

    public init(project: String) {
        self.project = project
    }

    public var topic: String { "projects/\(project)/topics/\(Self.topicID)" }
    public var subscription: String { "projects/\(project)/subscriptions/\(Self.subscriptionID)" }
}

/// Get-or-create for the topic, Gmail's publish permission on it, and the pull subscription.
public struct PushSetup: Sendable {
    public let client: PubSubClient
    public let resources: PushResources

    public init(client: PubSubClient, resources: PushResources) {
        self.client = client
        self.resources = resources
    }

    public func ensure() async throws {
        try await ensureTopic()
        try await ensurePublisher()
        try await ensureSubscription()
    }

    func ensureTopic() async throws {
        do {
            try await client.getTopic(resources.topic)
        } catch PubSubError.notFound {
            do {
                try await client.createTopic(resources.topic)
                Log.push.info("Created Pub/Sub topic \(resources.topic, privacy: .public)")
            } catch PubSubError.alreadyExists {}
        }
    }

    func ensureSubscription() async throws {
        do {
            try await client.getSubscription(resources.subscription)
        } catch PubSubError.notFound {
            do {
                try await client.createSubscription(resources.subscription, topic: resources.topic)
                Log.push.info("Created Pub/Sub subscription \(resources.subscription, privacy: .public)")
            } catch PubSubError.alreadyExists {}
        }
    }

    func ensurePublisher() async throws {
        let policy = try await client.getIAMPolicy(resources.topic)
        guard let updated = Self.grantingPublisher(policy) else { return }
        try await client.setIAMPolicy(resources.topic, policy: updated)
        Log.push.info("Allowed Gmail to publish to \(resources.topic, privacy: .public)")
    }

    /// The policy with Gmail's service account added as publisher, or nil when it already is; other bindings and the etag are kept.
    public static func grantingPublisher(_ policy: JSONValue) -> JSONValue? {
        guard case .object(var object) = policy else { return nil }
        var bindings = object["bindings"]?.array ?? []
        let isPlain = { (binding: JSONValue) in binding["role"]?.string == PushResources.publisherRole && binding["condition"] == nil }
        if let index = bindings.firstIndex(where: isPlain), case .object(var binding) = bindings[index] {
            var members = binding["members"]?.array ?? []
            if members.contains(.string(PushResources.gmailPublisher)) { return nil }
            members.append(.string(PushResources.gmailPublisher))
            binding["members"] = .array(members)
            bindings[index] = .object(binding)
        } else {
            bindings.append(.object(["role": .string(PushResources.publisherRole), "members": .array([.string(PushResources.gmailPublisher)])]))
        }
        object["bindings"] = .array(bindings)
        return .object(object)
    }
}
