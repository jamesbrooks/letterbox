import Foundation
import GRDB

public struct GmailSearchPage: Sendable, Equatable {
    public var accountID: String
    public var threadIDs: [String]
    public var nextPageToken: String?
}

/// Gmail's own search (`threads.list?q=`), for mail beyond the cache.
public enum GmailSearch {
    public static let pageSize = 20

    /// One page of matching thread ids, newest first; the mailbox scope goes in `labelIds` so `q` stays as typed.
    public static func page(_ query: String, scope: MailboxSelection?, accountID: String, client: GmailClient, pageToken: String? = nil, pageSize: Int = pageSize) async throws -> GmailSearchPage {
        let labels = scope.map { [MailCache.scopeLabel($0)] } ?? []
        let list = try await client.threads(labelIDs: labels, query: query, pageToken: pageToken, maxResults: pageSize)
        return GmailSearchPage(accountID: accountID, threadIDs: (list.threads ?? []).map(\.id), nextPageToken: list.nextPageToken)
    }

    /// Thread headers (`format=metadata`) for results that aren't cached; they're only stored once opened.
    public static func metadata(_ threadIDs: [String], accountID: String, client: GmailClient, concurrency: Int = 4) async throws -> [ThreadRef: [CachedMessage]] {
        try await withThrowingTaskGroup(of: (String, [CachedMessage]).self) { group in
            var results: [ThreadRef: [CachedMessage]] = [:]
            var next = 0
            func add() {
                let id = threadIDs[next]
                next += 1
                group.addTask {
                    do {
                        let thread = try await client.thread(id: id, format: .metadata)
                        return (id, (thread.messages ?? []).map { CachedMessage(accountID: accountID, message: $0) })
                    } catch GmailError.notFound {
                        return (id, [])
                    }
                }
            }
            while next < min(concurrency, threadIDs.count) { add() }
            while let (id, messages) = try await group.next() {
                if !messages.isEmpty { results[ThreadRef(accountID: accountID, threadID: id)] = messages }
                if next < threadIDs.count { add() }
            }
            return results
        }
    }
}

extension Conversation {
    public var thread: ThreadRef { ThreadRef(accountID: accountID, threadID: threadID) }
}

extension MailCache {
    /// Which of these threads have messages in the cache.
    public func cachedThreads(_ threads: [ThreadRef]) throws -> Set<ThreadRef> {
        guard !threads.isEmpty else { return [] }
        return try writer.read { db in
            var found = Set<ThreadRef>()
            for (accountID, refs) in Dictionary(grouping: threads, by: \.accountID) {
                let ids = refs.map(\.threadID)
                let rows = try String.fetchAll(db, sql: "SELECT DISTINCT threadID FROM message WHERE accountID = ? AND threadID IN (\(databaseQuestionMarks(count: ids.count)))", arguments: StatementArguments([accountID] + ids))
                found.formUnion(rows.map { ThreadRef(accountID: accountID, threadID: $0) })
            }
            return found
        }
    }

    /// Result rows for cached threads, built the way search builds them.
    /// `matched` names the message each row showed, so it keeps standing for its thread.
    public func searchConversations(_ threads: [ThreadRef], matched: [ThreadRef: String] = [:], includesHidden: Bool) throws -> [ThreadRef: Conversation] {
        let cached = try cachedThreads(threads)
        guard !cached.isEmpty else { return [:] }
        return try writer.read { db in
            var result: [ThreadRef: Conversation] = [:]
            for thread in threads where cached.contains(thread) {
                let messages = try CachedMessage.filter(Column("accountID") == thread.accountID && Column("threadID") == thread.threadID).fetchAll(db)
                if let conversation = Self.conversation(thread, messages, matched: Set(matched[thread].map { [$0] } ?? []), includesHidden: includesHidden) { result[thread] = conversation }
            }
            return result
        }
    }
}
