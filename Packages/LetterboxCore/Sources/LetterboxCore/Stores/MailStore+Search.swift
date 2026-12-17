import Foundation

public enum GmailSearchStatus: Equatable, Sendable {
    case idle
    case searching
    /// Gmail has answered; `more` when another page is waiting.
    case done(more: Bool)
    case failed(String)
}

/// One search: the local results, and Gmail's hits split into cached threads (shown with the local results) and older ones.
struct SearchSession {
    var query: SearchQuery
    var scope: MailboxSelection?
    var local: [Conversation] = []
    /// Gmail hits that are cached; they join the local results even when the local index missed them.
    var gmailCached: [ThreadRef] = []
    /// Gmail hits that weren't cached when found, in display order; they stay in that section for this search.
    var olderOrder: [ThreadRef] = []
    /// Their headers as fetched, with local actions applied; used until a thread is cached.
    var older: [ThreadRef: [CachedMessage]] = [:]
    /// Older threads that have since been cached (opened), built from the cache.
    var olderCached: [ThreadRef: Conversation] = [:]
    var pageTokens: [String: String] = [:]
    var generation = 0

    func olderConversations() -> [Conversation] {
        olderOrder.compactMap { thread in
            olderCached[thread] ?? older[thread].flatMap { MailCache.conversation(thread, $0, matched: [], includesHidden: query.includesBinAndSpam) }
        }
    }

    /// Applies an action's label changes to older results held in memory; true when anything changed.
    mutating func applyToOlder(_ effects: [String: [MessageChange]]) -> Bool {
        var changed = false
        for (thread, messages) in older {
            guard let changes = effects[thread.accountID], !changes.isEmpty else { continue }
            let byID = Dictionary(changes.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
            older[thread] = messages.map { message in
                guard let change = byID[message.messageID] else { return message }
                changed = true
                var message = message
                message.labelIDs = change.applied(to: message.labelIDs)
                return message
            }
        }
        return changed
    }
}

struct SearchTasks {
    var local: Task<Void, Never>?
    var gmail: Task<Void, Never>?
    /// A query run hasn't finished yet, so a refresh in the meantime must run the query too.
    var freshPending = false

    func cancel() {
        local?.cancel()
        gmail?.cancel()
    }
}

extension MailStore {
    public var isSearching: Bool { search != nil }

    /// Words to highlight in result rows.
    public var highlightTerms: [String] { search?.query.highlightTerms ?? [] }

    /// A combined folder's labels differ per account, so searching it covers all mailboxes.
    var searchScope: MailboxSelection? {
        if searchAllMailboxes { return nil }
        if case .folder = selection { return nil }
        return selection
    }

    func searchTextChanged() {
        let query = SearchQuery(searchText)
        if query.isEmpty {
            endSearch(restoringSelection: true)
        } else {
            if search == nil { selectionBeforeSearch = listSelection }
            startSearch(query)
        }
    }

    func restartSearch() {
        guard let search else { return }
        startSearch(search.query)
    }

    /// Clears the search and shows the mailbox again, with the selection it had before.
    public func endSearch(restoringSelection: Bool = true) {
        searchTasks.cancel()
        let previous = selectionBeforeSearch
        selectionBeforeSearch = nil
        gmailSearch = .idle
        guard search != nil else { return }
        search = nil
        if !searchText.isEmpty { searchText = "" }
        listSelection.clear()
        rebuildList()
        if restoringSelection, let previous, let focus = previous.focus, rowIDs.contains(focus) { listSelection = previous }
    }

    private func startSearch(_ query: SearchQuery) {
        searchTasks.cancel()
        searchTasks.freshPending = false
        let generation = (search?.generation ?? 0) + 1
        search = SearchSession(query: query, scope: searchScope, generation: generation)
        listSelection.clear()
        gmailSearch = .idle
        rebuildList()
        runLocalSearch(fresh: true)
        scheduleGmailSearch(generation)
    }

    /// Runs the local query off the main actor (`fresh`), or just refreshes the rows already shown; rows only leave when deleted or uncached,
    /// so reading or archiving a result doesn't pull it out from under the selection.
    func runLocalSearch(fresh: Bool = false) {
        guard let services, let session = search else { return }
        let fresh = fresh || searchTasks.freshPending
        searchTasks.freshPending = fresh
        let accountIDs = accounts.map(\.id)
        let older = session.olderOrder
        let shown = Dictionary(session.local.map { ($0.thread, $0.message.messageID) }, uniquingKeysWith: { a, _ in a })
        let start = ContinuousClock.now
        searchTasks.local?.cancel()
        searchTasks.local = Task { [weak self] in
            let task = Task.detached(priority: .userInitiated) { () -> ([Conversation], [ThreadRef: Conversation])? in
                let cache = services.cache
                let hidden = session.query.includesBinAndSpam
                var hits: [Conversation] = []
                if fresh {
                    guard let found = try? cache.search(session.query, scope: session.scope, accountIDs: accountIDs, including: session.gmailCached, excluding: Set(older.map(\.id))) else { return nil }
                    hits = found
                }
                let found = Set(hits.map(\.thread))
                let kept = (try? cache.searchConversations(shown.keys.filter { !found.contains($0) }, matched: shown, includesHidden: hidden)) ?? [:]
                let local = (hits + kept.values).sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
                let cached = (try? cache.searchConversations(older, includesHidden: hidden)) ?? [:]
                return (local, cached)
            }
            guard let (local, cached) = await task.value, let self, !Task.isCancelled, self.search?.generation == session.generation else { return }
            let elapsed = ContinuousClock.now - start
            Log.ui.debug("Local search (\(fresh ? "query" : "refresh", privacy: .public)) has \(local.count) conversations after \(elapsed / .milliseconds(1), format: .fixed(precision: 1)) ms")
            self.searchTasks.freshPending = false
            self.search?.local = local
            self.search?.olderCached = cached
            self.rebuildList()
        }
    }

    private var searchClients: [(String, GmailClient)] {
        guard let services else { return [] }
        let scopeAccount: String? = switch searchScope {
        case .account(let id, _), .label(let id, _): id
        default: nil
        }
        return accounts
            .filter { $0.status != .signedOut && $0.status != .needsSignIn && $0.status != .signingIn && (scopeAccount == nil || $0.id == scopeAccount) }
            .filter { services.hasRefreshToken($0.id) }
            .map { ($0.id, services.service(for: $0.id, limit: config.sync.recentMessages).client.with(priority: .interactive)) }
    }

    private func scheduleGmailSearch(_ generation: Int) {
        guard let session = search, session.query.raw.trimmingCharacters(in: .whitespaces).count >= 2 else { return }
        let clients = searchClients
        guard !clients.isEmpty else { return }
        let delay = gmailSearchDelay
        searchTasks.gmail = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.fetchGmailPage(clients.map { ($0.0, $0.1, nil) }, generation: generation)
        }
    }

    /// Fetches the next page from every account that has one, when the list reaches its end.
    public func reachedEndOfList() {
        guard let session = search, !session.pageTokens.isEmpty, case .done(more: true) = gmailSearch else { return }
        let clients = searchClients.compactMap { id, client in session.pageTokens[id].map { (id, client, Optional($0)) } }
        guard !clients.isEmpty else { return }
        searchTasks.gmail = Task { [weak self] in
            await self?.fetchGmailPage(clients, generation: session.generation)
        }
    }

    private func fetchGmailPage(_ clients: [(String, GmailClient, String?)], generation: Int) async {
        guard let services, let session = search, session.generation == generation else { return }
        gmailSearch = .searching
        let raw = session.query.raw
        let scope = session.scope
        let cache = services.cache
        do {
            let pages = try await withThrowingTaskGroup(of: (GmailSearchPage, [ThreadRef: [CachedMessage]]).self) { group in
                for (accountID, client, token) in clients {
                    group.addTask {
                        let page = try await GmailSearch.page(raw, scope: scope, accountID: accountID, client: client, pageToken: token)
                        let refs = page.threadIDs.map { ThreadRef(accountID: accountID, threadID: $0) }
                        let cached = try cache.cachedThreads(refs)
                        let missing = refs.filter { !cached.contains($0) }.map(\.threadID)
                        let fetched = missing.isEmpty ? [:] : try await GmailSearch.metadata(missing, accountID: accountID, client: client)
                        return (page, fetched)
                    }
                }
                var results: [(GmailSearchPage, [ThreadRef: [CachedMessage]])] = []
                for try await result in group { results.append(result) }
                return results
            }
            guard !Task.isCancelled, var current = search, current.generation == generation else { return }
            let shown = Set(current.olderOrder)
            var newOlder: [(ThreadRef, Date)] = []
            for (page, fetched) in pages {
                for id in page.threadIDs {
                    let thread = ThreadRef(accountID: page.accountID, threadID: id)
                    if let messages = fetched[thread] {
                        guard !shown.contains(thread) else { continue }
                        current.older[thread] = messages
                        newOlder.append((thread, messages.map(\.date).max() ?? .distantPast))
                    } else if !fetched.keys.contains(thread), !current.gmailCached.contains(thread), !shown.contains(thread) {
                        current.gmailCached.append(thread)
                    }
                }
                current.pageTokens[page.accountID] = page.nextPageToken
            }
            current.olderOrder += newOlder.sorted { $0.1 > $1.1 }.map(\.0)
            current.pageTokens = current.pageTokens.filter { !$0.value.isEmpty }
            search = current
            gmailSearch = .done(more: !current.pageTokens.isEmpty)
            Log.ui.info("Gmail search added \(newOlder.count) older results")
            rebuildList()
            runLocalSearch(fresh: true)
        } catch is CancellationError {
        } catch {
            guard search?.generation == generation else { return }
            Log.ui.error("Gmail search failed: \(error.localizedDescription, privacy: .public)")
            gmailSearch = .failed(error.isOffline ? "Searching older mail needs a connection." : error.localizedDescription)
        }
    }
}
