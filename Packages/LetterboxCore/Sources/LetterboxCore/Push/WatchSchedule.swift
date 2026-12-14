import Foundation

/// When a Gmail watch needs renewing: Google lets it lapse after 7 days, Letterbox renews daily.
public enum WatchSchedule {
    public static let renewEvery: TimeInterval = 24 * 3600
    public static let nearExpiry: TimeInterval = 12 * 3600

    public static func needsRenewal(_ state: WatchState?, topic: String, now: Date) -> Bool {
        guard let state, state.topic == topic else { return true }
        return now.timeIntervalSince(state.renewedAt) >= renewEvery || state.expiration.timeIntervalSince(now) <= nearExpiry
    }
}

/// The payload Gmail publishes: which mailbox changed and its latest history id.
public struct GmailPushNotice: Codable, Equatable, Sendable {
    public var emailAddress: String
    public var historyId: String

    public init(emailAddress: String, historyId: String) {
        self.emailAddress = emailAddress
        self.historyId = historyId
    }

    private enum CodingKeys: String, CodingKey { case emailAddress, historyId }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        emailAddress = try container.decode(String.self, forKey: .emailAddress)
        if let number = try? container.decode(UInt64.self, forKey: .historyId) {
            historyId = String(number)
        } else {
            historyId = try container.decode(String.self, forKey: .historyId)
        }
    }

    /// Decodes Pub/Sub's base64 `data` field; nil for anything that isn't a Gmail notice.
    public init?(base64 data: String?) {
        guard let data, let decoded = Data(base64Encoded: data) ?? Data(base64URLEncoded: data),
              let notice = try? JSONDecoder().decode(GmailPushNotice.self, from: decoded) else { return nil }
        self = notice
    }
}
