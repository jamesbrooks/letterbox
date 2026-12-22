import Foundation
import Observation

/// Which codes were copied and when, so the list chip can say Copied and the reader can offer Archive.
@MainActor
@Observable
public final class SignInCopies {
    public static let copiedFor: TimeInterval = 1.5
    private var copied: [String: Date] = [:]
    @ObservationIgnored private let now: () -> Date

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Records a copy of the message's code; nothing else changes, so the mail stays where it is.
    public func didCopy(_ message: CachedMessage) {
        copied[message.id] = now()
    }

    /// The chip reads Copied for a moment after a copy.
    public func showsCopied(_ message: CachedMessage) -> Bool {
        guard let date = copied[message.id] else { return false }
        return now().timeIntervalSince(date) < Self.copiedFor
    }

    /// Copied at some point this session, so the reader asks whether James is finished with it.
    public func wasCopied(_ message: CachedMessage) -> Bool {
        copied[message.id] != nil
    }
}
