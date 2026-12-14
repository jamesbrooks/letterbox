import Foundation

/// Runs one job at a time; requests that arrive while it runs collapse into a single follow-up run.
public actor SyncScheduler {
    private let job: @Sendable () async -> Void
    private var running: Task<Void, Never>?
    private var pending = false

    public init(job: @escaping @Sendable () async -> Void) {
        self.job = job
    }

    public func request() {
        if running != nil {
            pending = true
            return
        }
        running = Task { await loop() }
    }

    public func waitUntilIdle() async {
        while let running { await running.value }
    }

    private func loop() async {
        repeat {
            pending = false
            await job()
        } while pending
        running = nil
    }
}
