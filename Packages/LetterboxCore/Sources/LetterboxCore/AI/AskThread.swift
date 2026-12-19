#if os(macOS)
import Foundation
import Observation

/// Claude's answer to a question about a thread: one line, and the passages it rests on, copied from the mail.
public struct ThreadAnswer: Codable, Equatable, Sendable {
    public var answer: String
    public var passages: [String]

    public init(answer: String, passages: [String] = []) {
        self.answer = answer
        self.passages = passages
    }
}

public enum ThreadAsk {
    public static let task = "thread-ask"
    public static let maxPassages = 5

    public static func key(_ thread: [CachedMessage], question: String) -> String? {
        ThreadSummaries.key(thread).map { "\($0)|\(SearchAsk.normalised(question))" }
    }

    public static func prompt(question: String, subject: String, input: (text: String, omitted: Int)) -> String {
        var prompt = "Question: \(SearchAsk.normalised(question))\n\nSubject: \(subject)\n"
        if input.omitted > 0 { prompt += "(\(input.omitted) older messages left out.)\n" }
        return prompt + "\n" + input.text
    }

    /// The passages found in the bodies' find texts, as those texts have them, so find can match them exactly.
    public static func needles(_ passages: [String], in texts: [String]) -> [String] {
        var needles: [String] = []
        for passage in passages.prefix(maxPassages) {
            guard let found = texts.lazy.compactMap({ FindText.locate(passage, in: $0) }).first else { continue }
            if !needles.contains(where: { $0.caseInsensitiveCompare(found) == .orderedSame }) { needles.append(found) }
        }
        return needles
    }

    public static let schema = #"{"type":"object","properties":{"answer":{"type":"string","description":"The answer in one short line"},"passages":{"type":"array","maxItems":5,"items":{"type":"string"},"description":"Up to 5 short passages copied exactly from the emails that support the answer"}},"required":["answer","passages"],"additionalProperties":false}"#

    public static let system = """
    You answer a question about an email thread for its reader in a mail app. Reply only through the JSON schema.
    answer: one short line (at most 25 words), plain words, no markdown. If the thread doesn't say, answer that it doesn't say.
    passages: up to 5 short passages (a phrase or one sentence each, under 200 characters) that support the answer, copied character for character from the email text: same words, same spelling, no ellipses, no changes. Leave out the From and Date lines. Empty if nothing supports it.
    Write in the thread's language.
    """
}

/// Answers a question about a thread from its bodies, or the cache.
public struct ThreadAsker: Sendable {
    let summarizer: ThreadSummarizer

    public init(summarizer: ThreadSummarizer) {
        self.summarizer = summarizer
    }

    public func ask(_ question: String, about thread: [CachedMessage]) async throws -> ThreadAnswer {
        let messages = ThreadSummaries.messages(thread)
        guard let key = ThreadAsk.key(thread, question: question), let newest = messages.last else { throw AIError.badOutput("empty thread") }
        let data: Data
        if let stored = try await summarizer.runner.storedAnswer(task: ThreadAsk.task, key: key) {
            data = stored
        } else {
            let texts = try await summarizer.texts(messages)
            let prompt = ThreadAsk.prompt(question: question, subject: newest.subject, input: ThreadSummaries.input(texts))
            data = try await summarizer.runner.cached(task: ThreadAsk.task, key: key, prompt: { prompt }, schema: ThreadAsk.schema, system: ThreadAsk.system)
        }
        guard let answer = try? JSONDecoder().decode(ThreadAnswer.self, from: data), !answer.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AIError.badOutput("answer") }
        return answer
    }
}

/// The find bar's question: working, answered or failed, for the question asked.
@MainActor
@Observable
public final class ThreadAskStore {
    public enum State: Equatable, Sendable {
        case idle
        case working(question: String)
        case answered(question: String, ThreadAnswer)
        case failed(question: String, AIError)
    }

    public private(set) var state = State.idle
    @ObservationIgnored private let asker: ThreadAsker?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// Called once an answer or error is in, so find can recount.
    @ObservationIgnored public var onFinish: (@MainActor () -> Void)?

    public init(asker: ThreadAsker?) {
        self.asker = asker
    }

    public var isAvailable: Bool { asker != nil }

    public var answer: ThreadAnswer? {
        if case .answered(_, let answer) = state { answer } else { nil }
    }

    public func ask(_ question: String, about thread: [CachedMessage]) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let asker, !question.isEmpty, !thread.isEmpty else { return }
        clear()
        state = .working(question: question)
        let generation = generation
        task = Task { [weak self] in
            let state: State
            do {
                state = .answered(question: question, try await asker.ask(question, about: thread))
            } catch is CancellationError {
                return
            } catch let error as AIError {
                state = .failed(question: question, error)
            } catch {
                state = .failed(question: question, .failed(error.localizedDescription))
            }
            guard let self, self.generation == generation else { return }
            self.state = state
            self.onFinish?()
        }
    }

    /// Drops the answer, or a call still running, and goes back to ordinary find.
    public func clear() {
        generation += 1
        task?.cancel()
        task = nil
        if state != .idle { state = .idle }
    }
}
#endif
