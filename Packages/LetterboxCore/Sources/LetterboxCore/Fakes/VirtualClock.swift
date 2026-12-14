#if DEBUG
import Foundation

/// Test time: a sleep moves the clock to its deadline and returns at once, and sleeps that start together end together.
public final class VirtualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    public init(_ start: Date = .now) {
        current = start
    }

    public var now: @Sendable () -> Date { { [self] in lock.withLock { current } } }
    public var sleep: @Sendable (TimeInterval) async throws -> Void { { [self] in try await self.pass($0) } }

    private func pass(_ delay: TimeInterval) async throws {
        try Task.checkCancellation()
        let deadline = lock.withLock { Self.after(current, delay) }
        for _ in 0 ..< 8 { await Task.yield() }
        lock.withLock { current = max(current, deadline) }
    }

    public func advance(_ seconds: TimeInterval) {
        lock.withLock { current = Self.after(current, seconds) }
    }

    // A delay shorter than Date's resolution still has to move time, or a waiter polling the clock never wakes.
    private static func after(_ date: Date, _ delay: TimeInterval) -> Date {
        guard delay > 0 else { return date }
        let start = date.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: max(start + delay, start.nextUp))
    }
}
#endif
