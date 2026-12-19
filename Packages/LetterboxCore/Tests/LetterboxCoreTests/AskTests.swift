#if os(macOS)
import Foundation
import Testing
@testable import LetterboxCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func runner(_ cli: FakeClaudeCLI, cache: MailCache, ai: AppConfig.AI = AppConfig.AI()) -> ClaudeRunner {
    ClaudeRunner(cli: cli, cache: cache, settings: { ai }, now: { start }, calendar: utc)
}

private let context = SearchAskContext(
    today: start,
    accounts: [
        .init(id: "work", name: "Work", labels: ["Pull Requests", "Clients/Acme"]),
        .init(id: "personal", name: "Personal", labels: []),
    ],
    folders: [.init(name: "Builds", labels: ["work:Pull Requests", "personal:CI"])]
)

struct SearchAskTests {
    let cache = try! MailCache.inMemory()

    @Test func promptCarriesTheDateAccountsLabelsAndFolders() {
        let prompt = SearchAsk.prompt(words: "  invoices   from the plumber ", context: context, calendar: utc)
        #expect(prompt.contains("Today is Friday 2027-01-15."))
        #expect(prompt.contains("- Work (work): label:pull-requests, label:clients-acme"))
        #expect(prompt.contains("- Personal (personal): no labels"))
        #expect(prompt.contains("- Builds: work:Pull Requests, personal:CI"))
        #expect(prompt.hasSuffix("Search for: invoices from the plumber"))
        for word in ["from:", "subject:", "label:", "in:anywhere", "is:unread", "has:attachment", "older_than:", "newer_than:", "before:", "after:", "OR", "double quotes"] {
            #expect(SearchAsk.system.contains(word))
        }
    }

    @Test func contextComesFromConfigAndAccountLabels() {
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "work", name: "Work", gmail: "jo@example.com")]
        config.sidebar.favourites = [.folder(AppConfig.Folder(name: "Builds", labels: [AppConfig.LabelReference(accountID: "work", name: "CI")]))]
        let accounts = [AccountState(id: "work", name: "Work", gmail: "jo@example.com", status: .ready, labels: [GmailLabel(id: "INBOX", name: "INBOX", type: "system"), GmailLabel(id: "L1", name: "Receipts")])]
        let built = SearchAskContext(config: config, accounts: accounts, today: start)
        #expect(built.accounts == [.init(id: "work", name: "Work", labels: ["Receipts"])])
        #expect(built.folders == [.init(name: "Builds", labels: ["work:CI"])])
    }

    @Test func answersAreCachedByWordsAndDay() async throws {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"query":"from:plumber invoice after:2026/10/01 before:2026/11/01"}"#) }
        let asker = SearchAsker(runner: runner(cli, cache: cache), calendar: utc)
        let query = try await asker.query(for: "invoices from the plumber in October", context: context)
        #expect(query == "from:plumber invoice after:2026/10/01 before:2026/11/01")
        _ = try await asker.query(for: " invoices  from the plumber in October", context: context)
        #expect(cli.requests.count == 1)
        var tomorrow = context
        tomorrow.today = start.addingTimeInterval(86_400)
        _ = try await asker.query(for: "invoices from the plumber in October", context: tomorrow)
        #expect(cli.requests.count == 2)
        #expect(cli.requests[0].schema == SearchAsk.schema)
    }

    @Test func anEmptyQueryIsBadOutput() async {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"query":"  "}"#) }
        let asker = SearchAsker(runner: runner(cli, cache: cache), calendar: utc)
        await #expect(throws: AIError.badOutput("empty query")) { _ = try await asker.query(for: "anything", context: context) }
    }
}

@MainActor
struct SearchAskStoreTests {
    let cache = try! MailCache.inMemory()

    final class Field {
        var text = ""
    }

    func store(_ cli: FakeClaudeCLI, field: Field, ai: AppConfig.AI = AppConfig.AI()) -> SearchAskStore {
        let asker = SearchAsker(runner: runner(cli, cache: cache, ai: ai), calendar: utc)
        return SearchAskStore(asker: asker, context: { context }, text: { field.text }, setText: { field.text = $0 })
    }

    @Test func replacesTheWordsAndPutsThemBack() async {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"query":"from:sam has:attachment"}"#) }
        let field = Field()
        field.text = "files Sam sent"
        let store = store(cli, field: field)
        store.ask()
        #expect(store.isWorking)
        await store.task?.value
        #expect(!store.isWorking)
        #expect(field.text == "from:sam has:attachment")
        #expect(store.asked == .init(words: "files Sam sent", query: "from:sam has:attachment"))
        #expect(store.canUndo)
        store.restore()
        #expect(field.text == "files Sam sent")
        #expect(store.asked == nil)
        #expect(!store.canUndo)
    }

    @Test func undoOnlyWhileTheFieldHoldsTheQuery() async {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"query":"from:sam"}"#) }
        let field = Field()
        field.text = "mail from Sam"
        let store = store(cli, field: field)
        store.ask()
        await store.task?.value
        field.text = "from:sam is:unread"
        store.textChanged(field.text)
        #expect(!store.canUndo)
        #expect(store.asked != nil)
        field.text = ""
        store.textChanged("")
        #expect(store.asked == nil)
    }

    @Test func errorsLeaveTheWordsAlone() async {
        let cli = FakeClaudeCLI { _ in Data(#"{"type":"result","is_error":true,"result":"Not logged in · Please run /login"}"#.utf8) }
        let field = Field()
        field.text = "receipts this week"
        let store = store(cli, field: field)
        store.ask()
        await store.task?.value
        #expect(store.error == .loggedOut)
        #expect(field.text == "receipts this week")
        #expect(store.asked == nil)
        store.textChanged("receipts this month")
        #expect(store.error == nil)
    }

    @Test func turnedOffOrOverTheLimitSaysWhy() async {
        var ai = AppConfig.AI()
        ai.enabled = false
        let field = Field()
        field.text = "receipts"
        let off = store(FakeClaudeCLI(), field: field, ai: ai)
        off.ask()
        await off.task?.value
        #expect(off.error == .disabled)
        ai.enabled = true
        ai.dailyLimit = 1
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"query":"receipts"}"#) }
        let limited = store(cli, field: field, ai: ai)
        limited.ask()
        await limited.task?.value
        field.text = "invoices"
        limited.ask()
        await limited.task?.value
        #expect(limited.error == .overDailyLimit(1))
        #expect(field.text == "invoices")
    }

    @Test func typingWhileItRunsDropsTheAnswer() async {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"query":"from:sam"}"#) }
        cli.holds = true
        let field = Field()
        field.text = "mail from Sam"
        let store = store(cli, field: field)
        store.ask()
        while cli.heldCount < 1 { await Task.yield() }
        field.text = "mail from Sam about tiles"
        cli.releaseAll()
        await store.task?.value
        #expect(field.text == "mail from Sam about tiles")
        #expect(store.asked == nil)
        #expect(!store.isWorking)
    }
}

struct ThreadAskTests {
    let cache = try! MailCache.inMemory()

    func message(_ id: String, minutes: Double, labels: [String] = ["INBOX"]) -> CachedMessage {
        var message = CachedMessage(accountID: "work", message: GmailMessage(id: id, threadId: "t1", labelIds: labels))
        message.date = start.addingTimeInterval(minutes * 60)
        message.fromName = "Sam Example"
        message.fromAddress = "sam@example.com"
        message.subject = "Deploy plan"
        return message
    }

    func asker(_ cli: FakeClaudeCLI, texts: [String: String]) -> ThreadAsker {
        ThreadAsker(summarizer: ThreadSummarizer(runner: runner(cli, cache: cache)) { texts[$0.messageID] ?? "" })
    }

    @Test func asksWithTheThreadTextAndCachesByThreadNewestAndQuestion() async throws {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"answer":"Thursday at 9","passages":["deploy on Thursday at 9"]}"#) }
        let thread = [message("m1", minutes: 0), message("m2", minutes: 5), message("d1", minutes: 6, labels: ["DRAFT"])]
        let texts = ["m1": "Can we deploy on Thursday at 9?\n\nOn Mon, Sam wrote:\n> old", "m2": "Yes, Thursday works.", "d1": "Draft words"]
        let asker = asker(cli, texts: texts)
        let answer = try await asker.ask(" when is the deploy? ", about: thread)
        #expect(answer == ThreadAnswer(answer: "Thursday at 9", passages: ["deploy on Thursday at 9"]))
        let request = try #require(cli.requests.first)
        #expect(request.prompt.hasPrefix("Question: when is the deploy?\n\nSubject: Deploy plan\n"))
        #expect(request.prompt.contains("Can we deploy on Thursday at 9?"))
        #expect(!request.prompt.contains("Draft words"))
        #expect(request.schema == ThreadAsk.schema)
        #expect(ThreadAsk.key(thread, question: "when is the deploy?") == "work/t1/m2|when is the deploy?")
        _ = try await asker.ask("when is the deploy?", about: thread)
        #expect(cli.requests.count == 1)
        _ = try await asker.ask("who is deploying?", about: thread)
        _ = try await asker.ask("when is the deploy?", about: thread + [message("m3", minutes: 9)])
        #expect(cli.requests.count == 3)
    }

    @Test func passagesBecomeExactNeedlesOrAreDropped() {
        let texts = ["Hi Jo,\n\nWe can  deploy\non Thursday\u{00A0}at 9 if the\ttests pass.", "Thanks,\nSam"]
        let needles = ThreadAsk.needles(["deploy on thursday at 9", "  if the tests pass.", "deploy on Friday", "x", "Thanks, Sam"], in: texts)
        #expect(needles == ["deploy\non Thursday\u{00A0}at 9", "if the\ttests pass.", "Thanks,\nSam"])
        #expect(ThreadAsk.needles(Array(repeating: "Thanks, Sam", count: 7), in: texts) == ["Thanks,\nSam"])
    }

    @Test func severalNeedlesMatchInOrderWithoutOverlaps() {
        let text = "The deploy is Thursday. Deploy at 9, Thursday morning."
        let ranges = FindText.ranges(of: ["thursday", "deploy at 9", "deploy"], in: text)
        #expect(ranges.map { String(text[$0]) } == ["deploy", "Thursday", "Deploy at 9", "Thursday"])
        #expect(FindText.count(["is thursday", "thursday"], inText: text) == 2)
        #expect(FindText.count([], inText: text) == 0)
    }
}

@MainActor
struct ThreadAskStoreTests {
    let cache = try! MailCache.inMemory()

    func thread() -> [CachedMessage] {
        var message = CachedMessage(accountID: "work", message: GmailMessage(id: "m1", threadId: "t1", labelIds: ["INBOX"]))
        message.date = start
        message.subject = "Deploy plan"
        return [message]
    }

    func store(_ cli: FakeClaudeCLI) -> ThreadAskStore {
        ThreadAskStore(asker: ThreadAsker(summarizer: ThreadSummarizer(runner: runner(cli, cache: cache)) { _ in "Deploy on Thursday." }))
    }

    @Test func answersThenClears() async {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"answer":"Thursday","passages":["Deploy on Thursday"]}"#) }
        let store = store(cli)
        var finished = 0
        store.onFinish = { finished += 1 }
        store.ask("when?", about: thread())
        #expect(store.state == .working(question: "when?"))
        await store.task?.value
        #expect(store.state == .answered(question: "when?", ThreadAnswer(answer: "Thursday", passages: ["Deploy on Thursday"])))
        #expect(finished == 1)
        store.clear()
        #expect(store.state == .idle)
        #expect(store.answer == nil)
    }

    @Test func errorsAndStaleAnswers() async {
        let cli = FakeClaudeCLI { _ in FakeClaudeCLI.result(#"{"answer":"Thursday","passages":[]}"#) }
        cli.holds = true
        let store = store(cli)
        store.ask("when?", about: thread())
        while cli.heldCount < 1 { await Task.yield() }
        let running = store.task
        store.clear()
        cli.releaseAll()
        await running?.value
        #expect(store.state == .idle)

        let failing = self.store(FakeClaudeCLI { _ in throw AIError.timedOut })
        failing.ask("who?", about: thread())
        await failing.task?.value
        #expect(failing.state == .failed(question: "who?", .timedOut))
    }
}
#endif
