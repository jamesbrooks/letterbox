import Foundation

public enum SyncOutcome: Equatable, Sendable {
    case refreshed(threads: Int)
    case incremental(changedThreads: Int, deletedMessages: Int)
}

public actor SyncEngine {
    public static let windowLabels: Set<String> = ["INBOX", "SENT", "DRAFT", "STARRED"]
    public static let windowQuery = "in:inbox OR in:sent OR in:drafts OR is:starred"

    public let accountID: String
    private let client: GmailClient
    let cache: MailCache
    private var limit: Int
    private let firstPageSize: Int
    private let pageSize: Int
    private let concurrency: Int
    private var progress: (@Sendable (_ messages: Int, _ limit: Int) -> Void)?
    private var arrivals: [String] = []
    private var pinned: Set<String> = []
    private var filledPinned: Set<String> = []

    public init(accountID: String, client: GmailClient, cache: MailCache, limit: Int, firstPageSize: Int = 25, pageSize: Int = 100, concurrency: Int = 4) {
        self.accountID = accountID
        self.client = client
        self.cache = cache
        self.limit = limit
        self.firstPageSize = firstPageSize
        self.pageSize = pageSize
        self.concurrency = concurrency
    }

    public func setLimit(_ limit: Int) {
        self.limit = limit
    }

    /// User labels kept in the cache like the window: the favourite folders' labels.
    public func setPinnedLabels(_ labelIDs: Set<String>) {
        pinned = labelIDs
        filledPinned.formIntersection(labelIDs)
    }

    /// Reports how far the first fill of the recent window has got.
    public func setProgressHandler(_ handler: @escaping @Sendable (_ messages: Int, _ limit: Int) -> Void) {
        progress = handler
    }

    @discardableResult
    public func sync() async throws -> SyncOutcome {
        try await refreshUnreadCount()
        var outcome: SyncOutcome
        if let historyID = try cache.historyID(for: accountID) {
            do {
                outcome = try await syncHistory(from: historyID)
            } catch GmailError.notFound {
                Log.sync.info("History for \(self.accountID, privacy: .public) expired; refreshing the recent window")
                outcome = try await refreshWindow()
            }
            if try !cache.isWindowComplete(for: accountID) { outcome = try await refreshWindow() }
        } else {
            outcome = try await refreshWindow()
        }
        if case .refreshed = outcome { arrivals = [] }
        try await fillPinned()
        try await refreshUnreadCount()
        try await refreshLabelCounts()
        return outcome
    }

    /// Gmail's unread conversation count for each user label, shown beside it in the sidebar.
    public func refreshLabelCounts() async throws {
        for label in try cache.labels(for: accountID) where label.type == "user" {
            guard let counts = try? await client.labelCounts(id: label.id) else { continue }
            try cache.setLabelCount(LabelCount(unread: counts.threadsUnread ?? 0, total: counts.threadsTotal ?? 0), labelID: label.id, for: accountID)
        }
    }

    /// Message ids that history sync saw arrive in Inbox since the last call; window refreshes never report any.
    public func takeArrivals() -> [String] {
        defer { arrivals = [] }
        return arrivals
    }

    /// Takes Gmail's Inbox `threadsUnread` as the truth; fetched before and after so sent actions stop counting twice and new mail counts at once.
    public func refreshUnreadCount() async throws {
        let start = Date.now
        let counts = try await client.labelCounts(id: "INBOX")
        try cache.setInboxUnread(counts.threadsUnread ?? 0, for: accountID, fetchedAfter: start)
    }

    /// Fetches the newest window of threads without wiping what's cached; used on first run and when history has expired.
    public func refreshWindow() async throws -> SyncOutcome {
        let profile = try await client.profile()
        try cache.replaceLabels(try await client.labels(), for: accountID)
        let known = try cache.threadHistoryIDs(for: accountID)
        var counts = try cache.threadMessageCounts(for: accountID)
        var seen = Set<String>()
        var total = 0

        let inbox = try await client.threads(labelIDs: ["INBOX"], maxResults: firstPageSize)
        total += try await fetch(inbox.threads ?? [], using: client, known: known, counts: &counts, seen: &seen)
        if try cache.historyID(for: accountID) == nil { try cache.setHistoryID(profile.historyId, for: accountID) }
        progress?(min(total, limit), limit)

        let fill = client.with(priority: .background)
        var pageToken: String?
        repeat {
            let page = try await fill.threads(query: Self.windowQuery, pageToken: pageToken, maxResults: pageSize)
            total += try await fetch(page.threads ?? [], using: fill, known: known, counts: &counts, seen: &seen)
            progress?(min(total, limit), limit)
            pageToken = page.nextPageToken
        } while pageToken != nil && total < limit

        let stale = try cache.keptThreadIDs(for: accountID).subtracting(seen)
        if !stale.isEmpty { try cache.replaceThreads(try await fetchThreads(Array(stale), using: fill), for: accountID) }
        try cache.deleteThreads(notIn: seen, for: accountID)
        try cache.prune(accountID: accountID, limit: limit, pinned: pinned)
        try cache.setHistoryID(profile.historyId, for: accountID)
        try cache.setWindowComplete(for: accountID)
        Log.sync.info("Refreshed \(seen.count) threads for \(self.accountID, privacy: .public)")
        return .refreshed(threads: seen.count)
    }

    private func fetch(_ threads: [GmailThread], using client: GmailClient, known: [String: String], counts: inout [String: Int], seen: inout Set<String>) async throws -> Int {
        let fresh = threads.filter { !seen.contains($0.id) }
        var total = 0
        var needed: [String] = []
        for thread in fresh {
            seen.insert(thread.id)
            if let cached = known[thread.id], cached == thread.historyId, let count = counts[thread.id] {
                total += count
            } else {
                needed.append(thread.id)
            }
        }
        let fetched = try await fetchThreads(needed, using: client)
        try cache.replaceThreads(fetched, for: accountID)
        for thread in fetched {
            counts[thread.id] = thread.messages?.count ?? 0
            total += thread.messages?.count ?? 0
        }
        return total
    }

    private func fetchThreads(_ ids: [String], using client: GmailClient? = nil, onFetched: (@Sendable () -> Void)? = nil) async throws -> [GmailThread] {
        guard !ids.isEmpty else { return [] }
        let client = client ?? self.client
        let fetchOne: @Sendable (String) async throws -> GmailThread = { id in
            do {
                return try await client.thread(id: id, format: .metadata)
            } catch GmailError.notFound {
                return GmailThread(id: id, historyId: nil, snippet: nil, messages: [])
            }
        }
        return try await withThrowingTaskGroup(of: GmailThread.self) { group in
            var results: [GmailThread] = []
            var next = 0
            while next < min(concurrency, ids.count) {
                let id = ids[next]
                group.addTask { try await fetchOne(id) }
                next += 1
            }
            while let result = try await group.next() {
                results.append(result)
                onFetched?()
                if next < ids.count {
                    let id = ids[next]
                    group.addTask { try await fetchOne(id) }
                    next += 1
                }
            }
            return results
        }
    }

    public func syncHistory(from start: String) async throws -> SyncOutcome {
        var records: [HistoryRecord] = []
        var pageToken: String?
        var latest = start
        repeat {
            let page = try await client.history(startHistoryID: start, pageToken: pageToken)
            records += page.history ?? []
            latest = page.historyId
            pageToken = page.nextPageToken
        } while pageToken != nil

        let cachedThreads = Set(try cache.threadMessageCounts(for: accountID).keys)
        var affected = Set<String>()
        var deleted: [String] = []
        var labelChanges: [MailCache.LabelChange] = []
        var relevantAdds: [String: String] = [:]
        var threadHistory: [String: String] = [:]
        let kept = Self.windowLabels.union(pinned)
        let relevant = { (labels: [String]?) in (labels ?? []).contains(where: kept.contains) }

        for record in records {
            for added in record.messagesAdded ?? [] where (added.message.labelIds ?? []).contains("INBOX") && !arrivals.contains(added.message.id) {
                arrivals.append(added.message.id)
            }
            for added in record.messagesAdded ?? [] where relevant(added.message.labelIds) || cachedThreads.contains(added.message.threadId) {
                affected.insert(added.message.threadId)
            }
            deleted += (record.messagesDeleted ?? []).map(\.message.id)
            for change in record.labelsAdded ?? [] {
                labelChanges.append(.init(messageID: change.message.id, adding: change.labelIds))
                if relevant(change.labelIds) { relevantAdds[change.message.id] = change.message.threadId }
            }
            for change in record.labelsRemoved ?? [] {
                labelChanges.append(.init(messageID: change.message.id, removing: change.labelIds))
            }
            let touched = (record.labelsAdded ?? []).map(\.message) + (record.labelsRemoved ?? []).map(\.message) + (record.messagesDeleted ?? []).map(\.message)
            for message in touched { threadHistory[message.threadId] = record.id }
        }
        let cached = try cache.cachedMessageIDs(Set(relevantAdds.keys), accountID: accountID)
        for (messageID, threadID) in relevantAdds where !cached.contains(messageID) { affected.insert(threadID) }

        let threads = affected.isEmpty ? [] : try await fetchThreads(Array(affected))
        try cache.applyHistory(labelChanges: labelChanges, deleting: deleted, replacing: threads, threadHistory: threadHistory, for: accountID)
        if !records.isEmpty {
            try cache.replaceLabels(try await client.labels(), for: accountID)
            try cache.prune(accountID: accountID, limit: limit, pinned: pinned)
        }
        try cache.setHistoryID(latest, for: accountID)
        return .incremental(changedThreads: affected.count, deletedMessages: deleted.count)
    }
}

extension SyncEngine {
    /// Marks every unread message under a label read on Gmail, loaded or not; returns how many it changed.
    public func markAllRead(labelID: String) async throws -> Int {
        var ids: [String] = []
        var pageToken: String?
        repeat {
            let page = try await client.messages(labelIDs: [labelID, "UNREAD"], pageToken: pageToken, maxResults: 500)
            ids += (page.messages ?? []).map(\.id)
            pageToken = page.nextPageToken
        } while pageToken != nil
        if !ids.isEmpty { try await client.batchModify(messageIDs: ids, adding: [], removing: ["UNREAD"]) }
        return ids.count
    }

    /// Moves every message under a label to the Bin on Gmail, loaded or not; returns how many it moved.
    public func trashAll(labelID: String) async throws -> Int {
        var ids: [String] = []
        var pageToken: String?
        repeat {
            let page = try await client.messages(labelIDs: [labelID], pageToken: pageToken, maxResults: 500)
            ids += (page.messages ?? []).map(\.id)
            pageToken = page.nextPageToken
        } while pageToken != nil
        if !ids.isEmpty { try await client.batchModify(messageIDs: ids, adding: ["TRASH"], removing: []) }
        return ids.count
    }

    /// One page of a label's threads, newest first; threads cached at the same history id are read from the cache, not fetched.
    public func fetchLabelPage(_ labelID: String, pageToken: String? = nil, maxThreads: Int = 50, progress: (@Sendable (_ fetched: Int, _ total: Int) -> Void)? = nil) async throws -> LabelPage {
        let list = try await client.threads(labelIDs: [labelID], pageToken: pageToken, maxResults: maxThreads)
        let known = try cache.threadHistoryIDs(for: accountID)
        let threads = list.threads ?? []
        let reused = threads.filter { $0.historyId != nil && known[$0.id] == $0.historyId }.map(\.id)
        let needed = threads.map(\.id).filter { !reused.contains($0) }
        progress?(0, needed.count)
        let count = Locked(0)
        let fetched = try await fetchThreads(needed) {
            let done = count.withLock { $0 += 1; return $0 }
            progress?(done, needed.count)
        }
        let messages = try cache.messages(threadIDs: reused, accountID: accountID) + fetched.flatMap { thread in (thread.messages ?? []).map { CachedMessage(accountID: accountID, message: $0) } }
        return LabelPage(messages: messages, fetched: fetched, nextPageToken: list.nextPageToken)
    }

    /// Caches the newest page of each pinned label once per run; history sync keeps them current after that.
    private func fillPinned() async throws {
        let unfilled = pinned.subtracting(filledPinned).sorted()
        guard !unfilled.isEmpty else { return }
        for labelID in unfilled {
            let page = try await fetchLabelPage(labelID)
            try cache.replaceThreads(page.fetched, for: accountID)
            filledPinned.insert(labelID)
        }
        try cache.prune(accountID: accountID, limit: limit, pinned: pinned)
    }
}

public struct LabelPage: Sendable {
    public var messages: [CachedMessage]
    /// Threads fetched fresh, for storing when the label is cached.
    public var fetched: [GmailThread]
    public var nextPageToken: String?
}
