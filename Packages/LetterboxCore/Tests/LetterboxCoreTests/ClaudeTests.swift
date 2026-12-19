#if os(macOS)
import Foundation
import Testing
@testable import LetterboxCore

/// Stands in for the `claude` CLI: answers from a closure, counts calls, and can hold calls open.
final class FakeClaudeCLI: ClaudeCLI, @unchecked Sendable {
    private let lock = NSLock()
    private var requestsSeen: [ClaudeRequest] = []
    private var runningNow = 0
    private var mostRunning = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    var holds = false
    var answer: @Sendable (ClaudeRequest) throws -> Data

    init(answer: @escaping @Sendable (ClaudeRequest) throws -> Data = { _ in FakeClaudeCLI.result(#"{"stands":"Waiting on the quote","agreed":"","asked":""}"#) }) {
        self.answer = answer
    }

    var requests: [ClaudeRequest] { lock.withLock { requestsSeen } }
    var peak: Int { lock.withLock { mostRunning } }
    var heldCount: Int { lock.withLock { held.count } }

    func call(_ request: ClaudeRequest) async throws -> Data {
        let hold = lock.withLock {
            requestsSeen.append(request)
            runningNow += 1
            mostRunning = max(mostRunning, runningNow)
            return holds
        }
        if hold { await withCheckedContinuation { continuation in lock.withLock { held.append(continuation) } } }
        defer { lock.withLock { runningNow -= 1 } }
        return try answer(request)
    }

    func releaseAll() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holds = false
            defer { held = [] }
            return held
        }
        waiting.forEach { $0.resume() }
    }

    static func result(_ structured: String) -> Data {
        Data(#"{"type":"result","subtype":"success","is_error":false,"result":"","structured_output":\#(structured)}"#.utf8)
    }
}

struct ClaudeRunnerTests {
    let cache = try! MailCache.inMemory()

    func runner(_ cli: FakeClaudeCLI, ai: AppConfig.AI = AppConfig.AI(), clock: MutableClock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))) -> ClaudeRunner {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return ClaudeRunner(cli: cli, cache: cache, settings: { ai }, now: clock.now, calendar: calendar)
    }

    @Test func readsTheStructuredOutputFromOneResultOrAnArrayOfEvents() throws {
        let single = try ClaudeRunner.structuredOutput(from: FakeClaudeCLI.result(#"{"stands":"Done"}"#))
        #expect(String(decoding: single, as: UTF8.self) == #"{"stands":"Done"}"#)
        let events = Data(#"[{"type":"system","subtype":"init"},{"type":"assistant"},{"type":"result","is_error":false,"structured_output":{"stands":"Later"}}]"#.utf8)
        #expect(String(decoding: try ClaudeRunner.structuredOutput(from: events), as: UTF8.self) == #"{"stands":"Later"}"#)
    }

    @Test func errorsComeBackTyped() {
        let loggedOut = Data(#"{"type":"result","is_error":true,"result":"Not logged in · Please run /login"}"#.utf8)
        #expect(throws: AIError.loggedOut) { try ClaudeRunner.structuredOutput(from: loggedOut) }
        let failed = Data(#"{"type":"result","subtype":"error_max_turns","is_error":true,"result":"Something broke\nmore"}"#.utf8)
        #expect(throws: AIError.failed("Something broke")) { try ClaudeRunner.structuredOutput(from: failed) }
        #expect(throws: AIError.badOutput("no structured_output")) { try ClaudeRunner.structuredOutput(from: Data(#"{"type":"result","is_error":false,"result":"hi"}"#.utf8)) }
        #expect(throws: AIError.badOutput("not JSON")) { try ClaudeRunner.structuredOutput(from: Data("garbage".utf8)) }
        #expect(AIError.overDailyLimit(300).reason.contains("300"))
    }

    @Test func passesThePromptSchemaAndSettingsToTheCLI() async throws {
        let cli = FakeClaudeCLI()
        var ai = AppConfig.AI()
        ai.model = "claude-test"
        ai.effort = "medium"
        ai.claudePath = "/opt/claude"
        _ = try await runner(cli, ai: ai).run(prompt: "Hello", schema: "{}", system: "Be brief")
        let request = try #require(cli.requests.first)
        #expect(request == ClaudeRequest(prompt: "Hello", schema: "{}", system: "Be brief", model: "claude-test", effort: "medium", claudePath: "/opt/claude", timeout: 20))
        let arguments = ProcessClaudeCLI.arguments(for: request)
        #expect(!arguments.contains("Hello"))
        #expect(arguments.starts(with: ["-p", "--model", "claude-test", "--effort", "medium", "--tools", ""]))
        #expect(!arguments.contains("--bare"))
    }

    @Test func turnedOffMeansNoCall() async {
        let cli = FakeClaudeCLI()
        var ai = AppConfig.AI()
        ai.enabled = false
        await #expect(throws: AIError.disabled) { _ = try await runner(cli, ai: ai).run(prompt: "x", schema: "{}", system: "") }
        #expect(cli.requests.isEmpty)
    }

    @Test func runsAtMostTwoAtOnce() async throws {
        let cli = FakeClaudeCLI()
        cli.holds = true
        let runner = runner(cli)
        let calls = (0 ..< 4).map { index in Task { try await runner.run(prompt: "\(index)", schema: "{}", system: "") } }
        while cli.heldCount < 2 { await Task.yield() }
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(cli.requests.count == 2)
        cli.releaseAll()
        for call in calls { _ = try await call.value }
        #expect(cli.requests.count == 4)
        #expect(cli.peak == 2)
    }

    @Test func dailyLimitStopsCallsUntilTheNextDay() async throws {
        let cli = FakeClaudeCLI()
        var ai = AppConfig.AI()
        ai.dailyLimit = 2
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let runner = runner(cli, ai: ai, clock: clock)
        _ = try await runner.run(prompt: "1", schema: "{}", system: "")
        _ = try await runner.run(prompt: "2", schema: "{}", system: "")
        await #expect(throws: AIError.overDailyLimit(2)) { _ = try await runner.run(prompt: "3", schema: "{}", system: "") }
        #expect(cli.requests.count == 2)
        #expect(try await runner.callsToday() == 2)
        clock.advance(86_400)
        _ = try await runner.run(prompt: "4", schema: "{}", system: "")
        #expect(cli.requests.count == 3)
    }

    @Test func cachedAnswersAreReusedByTaskAndKey() async throws {
        let cli = FakeClaudeCLI()
        let runner = runner(cli)
        let first = try await runner.cached(task: "t", key: "a", prompt: { "one" }, schema: "{}", system: "")
        let again = try await runner.cached(task: "t", key: "a", prompt: { Issue.record("prompt built twice"); return "" }, schema: "{}", system: "")
        _ = try await runner.cached(task: "t", key: "b", prompt: { "two" }, schema: "{}", system: "")
        _ = try await runner.cached(task: "other", key: "a", prompt: { "three" }, schema: "{}", system: "")
        #expect(first == again)
        #expect(cli.requests.map(\.prompt) == ["one", "two", "three"])
    }

    @Test func failedCallsAreNotCached() async throws {
        let cli = FakeClaudeCLI { _ in throw AIError.loggedOut }
        let runner = runner(cli)
        await #expect(throws: AIError.loggedOut) { _ = try await runner.cached(task: "t", key: "a", prompt: { "x" }, schema: "{}", system: "") }
        #expect(try cache.aiResult(task: "t", key: "a") == nil)
    }
}

struct AIConfigTests {
    @Test func defaults() throws {
        let ai = try ConfigParser.parse("", platform: .macos).ai
        #expect(ai == AppConfig.AI())
        #expect(ai.enabled && ai.model == "claude-haiku-5-5" && ai.effort == "low" && ai.dailyLimit == 300)
        #expect(ai.summary == .auto && ai.summaryMinMessages == 4 && ai.claudePath == nil)
    }

    @Test func readsEveryKey() throws {
        let text = """
        [ai]
        enabled = false
        model = "claude-other"
        effort = "High"
        daily_limit = 50
        claude_path = "~/bin/claude"
        summary = "click"
        summary_min_messages = 3
        """
        let ai = try ConfigParser.parse(text, platform: .macos).ai
        #expect(!ai.enabled && ai.model == "claude-other" && ai.effort == "high" && ai.dailyLimit == 50)
        #expect(ai.claudePath == "~/bin/claude" && ai.summary == .click && ai.summaryMinMessages == 3)
    }

    @Test func badValuesNameTheLine() {
        let cases = [
            ("effort = \"max\"", "ai.effort"),
            ("daily_limit = 0", "ai.daily_limit"),
            ("summary = \"always\"", "ai.summary"),
            ("summary_min_messages = 1", "ai.summary_min_messages"),
            ("claude_path = \"claude\"", "ai.claude_path"),
            ("enabled = \"yes\"", "ai.enabled"),
        ]
        for (line, key) in cases {
            #expect {
                _ = try ConfigParser.parse("theme = \"baseline\"\n[ai]\n\(line)\n", platform: .macos)
            } throws: { error in
                guard let error = error as? ConfigError else { return false }
                return error.line == 3 && error.problem.contains(key)
            }
        }
    }
}

struct ThreadSummaryTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func message(_ id: String, minutes: Double, labels: [String] = ["INBOX"], from: String = "Sam Example") -> CachedMessage {
        var message = CachedMessage(accountID: "work", message: GmailMessage(id: id, threadId: "t1", labelIds: labels))
        message.date = start.addingTimeInterval(minutes * 60)
        message.fromName = from
        message.fromAddress = "sam@example.com"
        message.subject = "Kitchen quote"
        return message
    }

    @Test func eligibilityCountsMessagesButNotDrafts() {
        let thread = (0 ..< 3).map { message("m\($0)", minutes: Double($0)) } + [message("d", minutes: 9, labels: ["DRAFT"])]
        #expect(!ThreadSummaries.wantsByCount(thread, minimum: 4))
        #expect(ThreadSummaries.wantsByCount(thread + [message("m4", minutes: 5)], minimum: 4))
        #expect(ThreadSummaries.key(thread) == "work/t1/m2")
        #expect(ThreadSummaries.key([message("d", minutes: 9, labels: ["DRAFT"])]) == nil)
    }

    @Test func stripsQuotedHistoryAndSignatures() {
        let text = """
        Sounds good, Thursday works.

        Cheers,
        Sam
        --\u{20}
        Sam Example | Example Pty Ltd

        On Tue, 3 Dec 2026 at 10:00, Alex <alex@example.com> wrote:
        > Can we do Thursday?
        """
        #expect(ThreadSummaries.stripQuotes(text) == "Sounds good, Thursday works.\n\nCheers,\nSam")
        let wrapped = "Yes please.\nOn Tue, 3 Dec 2026 at 10:00, Alex Example\n<alex@example.com> wrote:\n> old"
        #expect(ThreadSummaries.stripQuotes(wrapped) == "Yes please.")
        let outlook = "Approved.\n\nFrom: Alex Example <alex@example.com>\nSent: Tuesday, 3 December 2026 10:00\nTo: Sam\nSubject: Quote"
        #expect(ThreadSummaries.stripQuotes(outlook) == "Approved.")
        let original = "Done.\n-----Original Message-----\nFrom: someone"
        #expect(ThreadSummaries.stripQuotes(original) == "Done.")
        #expect(ThreadSummaries.stripQuotes("On it.\n\nSent from my iPhone") == "On it.")
        #expect(ThreadSummaries.stripQuotes("From: the start of a list\nitems") == "From: the start of a list\nitems")
    }

    @Test func htmlIsCutAtItsQuotedHistory() {
        let html = #"<div>New words<br>here</div><div class="gmail_quote"><div>On Tue wrote:</div><blockquote>old words</blockquote></div>"#
        let text = ThreadSummaries.ownText(html: html, text: nil)
        #expect(text.contains("New words") && text.contains("here"))
        #expect(!text.contains("old words"))
        #expect(ThreadSummaries.ownText(html: "<p>ignored</p>", text: "Plain wins\n> quoted") == "Plain wins")
    }

    @Test func inputKeepsTheNewestMessagesWithinTheLimit() {
        let entries = (0 ..< 10).map { (message: message("m\($0)", minutes: Double($0), from: "Person \($0)"), text: String(repeating: "\($0)", count: 900)) }
        let input = ThreadSummaries.input(entries, limit: 3_000)
        #expect(input.omitted > 0)
        #expect(input.text.contains("Person 9"))
        #expect(!input.text.contains("Person 0"))
        #expect(input.text.count < 3_300)
        let ordered = ["Person 7", "Person 8", "Person 9"].compactMap { input.text.range(of: $0)?.lowerBound }
        #expect(ordered == ordered.sorted())
        let prompt = ThreadSummaries.prompt(subject: "Kitchen quote", input: input, reader: ["Jo Example <jo@example.com>"])
        #expect(prompt.hasPrefix("The reader is Jo Example <jo@example.com>.\nSubject: Kitchen quote\n(\(input.omitted) older messages left out.)"))
    }

    @Test func summaryLinesSkipEmptyParts() {
        #expect(ThreadSummary(stands: "Quote sent", agreed: "", asked: "Pick a date").lines == ["Quote sent", "Asked of you: Pick a date"])
        #expect(ThreadSummary(stands: "Done", agreed: "Thursday", asked: " ").lines == ["Done", "Agreed: Thursday"])
    }
}

@MainActor
struct SummaryStoreTests {
    let cache = try! MailCache.inMemory()
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func message(_ id: String, minutes: Double, labels: [String] = ["INBOX"]) -> CachedMessage {
        var message = CachedMessage(accountID: "work", message: GmailMessage(id: id, threadId: "t1", labelIds: labels))
        message.date = start.addingTimeInterval(minutes * 60)
        message.fromName = "Sam Example"
        message.fromAddress = "sam@example.com"
        message.subject = "Kitchen quote"
        return message
    }

    func conversation(_ thread: [CachedMessage]) -> Conversation {
        let newest = thread.max { $0.date < $1.date }!
        return Conversation(accountID: "work", threadID: "t1", message: newest, count: thread.count, isUnread: false, sender: "Sam Example")
    }

    func store(_ cli: FakeClaudeCLI, thread: Locked<[CachedMessage]>, texts: [String: String] = [:], mode: AppConfig.AI.SummaryMode = .auto) -> SummaryStore {
        var config = AppConfig()
        config.ai.summary = mode
        var account = AppConfig.Account(id: "work", name: "Work", gmail: "jo@example.com")
        account.identities = [AppConfig.Identity(address: "jo@example.com", name: "Jo Example", sendVia: "gmail")]
        config.accounts = [account]
        let settings = config.ai
        let runner = ClaudeRunner(cli: cli, cache: cache, settings: { settings }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let summarizer = ThreadSummarizer(runner: runner) { message in texts[message.messageID] ?? "Words from \(message.messageID)" }
        let store = SummaryStore(summarizer: summarizer) { _ in thread.withLock { $0 } }
        store.config = config
        return store
    }

    func settle(_ store: SummaryStore) async {
        var last: Task<Void, Never>?
        while let task = store.task, task != last {
            last = task
            await task.value
        }
    }

    @Test func autoModeSummarisesWhenTheThreadOpensAndReusesTheAnswer() async {
        let cli = FakeClaudeCLI()
        let thread = (0 ..< 4).map { message("m\($0)", minutes: Double($0)) }
        let box = Locked(thread)
        let store = store(cli, thread: box)
        store.show(conversation(thread))
        await settle(store)
        #expect(store.state == .done(ThreadSummary(stands: "Waiting on the quote")))
        let prompt = cli.requests.first?.prompt ?? ""
        #expect(prompt.contains("Jo Example <jo@example.com>") && prompt.contains("Words from m3"))

        store.show(nil)
        #expect(store.state == .hidden)
        store.show(conversation(thread))
        await settle(store)
        #expect(store.state == .done(ThreadSummary(stands: "Waiting on the quote")))
        #expect(cli.requests.count == 1)
    }

    @Test func aNewMessageSummarisesAgain() async {
        let cli = FakeClaudeCLI()
        var thread = (0 ..< 4).map { message("m\($0)", minutes: Double($0)) }
        let box = Locked(thread)
        let store = store(cli, thread: box)
        store.show(conversation(thread))
        await settle(store)
        thread.append(message("m4", minutes: 10))
        box.withLock { $0 = thread }
        store.show(conversation(thread))
        await settle(store)
        #expect(cli.requests.count == 2)
        #expect(cli.requests.last?.prompt.contains("Words from m4") == true)
    }

    @Test func shortThreadsAndDraftsGetNoStrip() async {
        let cli = FakeClaudeCLI()
        let short = (0 ..< 2).map { message("m\($0)", minutes: Double($0)) }
        let store = store(cli, thread: Locked(short))
        store.show(conversation(short))
        await settle(store)
        #expect(store.state == .hidden)

        let drafts = (0 ..< 5).map { message("d\($0)", minutes: Double($0), labels: ["DRAFT"]) }
        let draftStore = self.store(cli, thread: Locked(drafts))
        draftStore.show(conversation(drafts))
        await settle(draftStore)
        #expect(draftStore.state == .hidden)
        #expect(cli.requests.isEmpty)
    }

    @Test func oneLongMessageIsSummarised() async {
        let cli = FakeClaudeCLI()
        let single = [message("long", minutes: 0)]
        let store = store(cli, thread: Locked(single), texts: ["long": String(repeating: "word ", count: 1_300)])
        store.show(conversation(single))
        await settle(store)
        #expect(cli.requests.count == 1)
        if case .done = store.state {} else { Issue.record("expected a summary, got \(store.state)") }
    }

    @Test func clickModeWaitsForTheClick() async {
        let cli = FakeClaudeCLI()
        let thread = (0 ..< 4).map { message("m\($0)", minutes: Double($0)) }
        let store = store(cli, thread: Locked(thread), mode: .click)
        store.show(conversation(thread))
        await settle(store)
        #expect(store.state == .offer)
        #expect(cli.requests.isEmpty)
        store.summarise()
        #expect(store.state == .working)
        await settle(store)
        #expect(store.state == .done(ThreadSummary(stands: "Waiting on the quote")))
    }

    @Test func errorsShowAReasonAndRetryWorks() async {
        let cli = FakeClaudeCLI { _ in throw AIError.missingCLI }
        let thread = (0 ..< 4).map { message("m\($0)", minutes: Double($0)) }
        let store = store(cli, thread: Locked(thread))
        store.show(conversation(thread))
        await settle(store)
        #expect(store.state == .failed(.missingCLI))
        cli.answer = { _ in FakeClaudeCLI.result(#"{"stands":"Back","agreed":"","asked":""}"#) }
        store.summarise()
        await settle(store)
        #expect(store.state == .done(ThreadSummary(stands: "Back")))
    }
}
#endif
