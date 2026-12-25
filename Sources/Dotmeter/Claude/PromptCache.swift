import Foundation

/// Decides which questions of one conversation ask Claude to keep what it has read. Every question sends the whole
/// conversation again. A kept beginning is read back at a tenth of the price or less, but keeping it costs a
/// quarter more than plain input, and it is gone five minutes after the last request that used it.
///
/// So this keeps count. A question is marked when the one before was marked and can still be read back, or when
/// questions are coming quickly and the quarter would leave the conversation at most 5% dearer than with no marks
/// at all, even if nothing is ever read back. The count comes from what Claude says it kept and read; it is held
/// in memory only and ends with the conversation.
final class PromptCache: @unchecked Sendable {
    /// From the start of one request to the start of the next. The documented lifetime is five minutes; the ten
    /// seconds are for the way there.
    static let lifetime = Duration.seconds(290)
    static let writePremium = 0.25
    /// What a read saves: nine tenths on Haiku, more on the others.
    static let readSaving = 0.9
    static let allowance = 0.05

    /// One request, handed back when its answer starts.
    struct Request {
        fileprivate let number: Int
        fileprivate let size: Double
        fileprivate let messages: [ClaudeMessage]
        fileprivate let start: ContinuousClock.Instant
        fileprivate let expectsRead: Bool
        let marked: Bool
    }

    private let lock = NSLock()
    private var setting: [String] = []
    private var asked = 0
    /// Everything sent, in bytes: only shares of it matter, so it need not be in tokens.
    private var sent = 0.0
    /// What the marks have cost beyond that, in the same measure. Below zero once they have paid off.
    private var extra = 0.0
    private var lastStart: ContinuousClock.Instant?
    /// The messages Claude last said it has kept.
    private var kept: [ClaudeMessage]?
    /// Claude did not read back what it should have. Then there is nothing to gain here.
    private var missed = false
    /// A marked question was refused. This holds for the whole conversation, whatever the model.
    private var refused = false

    func ask(model: String, effort: String, system: String, messages: [ClaudeMessage], now: ContinuousClock.Instant = .now) -> Request {
        lock.lock()
        defer { lock.unlock() }
        // What is kept belongs to one model at one effort under one system prompt, and prices differ by model.
        if setting != [model, effort, system] {
            setting = [model, effort, system]
            (sent, extra, lastStart, kept, missed) = (0, 0, nil, nil, false)
        }
        let size = Double(messages.reduce(system.utf8.count) { $0 + $1.content.utf8.count })
        let quick = lastStart.map { now - $0 < Self.lifetime } ?? false
        let readable = quick && kept.map { messages.starts(with: $0) } ?? false
        let premium = size * Self.writePremium
        let marked = quick && !missed && !refused && (readable || extra + premium <= (sent + size) * Self.allowance)
        // Counted as wasted until the answer says otherwise, in case it never comes.
        if marked { extra += premium }
        asked += 1
        return Request(number: asked, size: size, messages: messages, start: now, expectsRead: marked && readable, marked: marked)
    }

    /// Claude sent an error in place of an answer: nothing was read, kept or charged.
    func turnedDown(_ request: Request) {
        lock.lock()
        defer { lock.unlock() }
        if request.marked, request.number == asked { extra -= request.size * Self.writePremium }
    }

    /// No more marks in this conversation.
    func stopMarking() { lock.withLock { refused = true } }

    /// The answer to a request has started. `usage` is what Claude counted for it.
    func answered(_ request: Request, usage: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        // An answer that was stopped, and overtaken by the next question, has nothing to say about it.
        guard request.number == asked else { return }
        func count(_ key: String) -> Double { (usage[key] as? NSNumber)?.doubleValue ?? 0 }
        let written = count("cache_creation_input_tokens"), read = count("cache_read_input_tokens")
        let total = count("input_tokens") + written + read
        sent += request.size
        lastStart = request.start
        kept = request.marked && written + read > 0 ? request.messages : nil
        guard request.marked, total > 0 else { return }
        extra += request.size * ((written - total) * Self.writePremium - read * Self.readSaving) / total
        if request.expectsRead, read == 0 { missed = true }
    }
}
