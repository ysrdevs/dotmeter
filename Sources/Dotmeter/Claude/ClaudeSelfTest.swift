import Foundation

extension DebugTools {
    /// `--self-test claude`: which questions are marked for Claude to keep, without Claude. A stand-in inside this
    /// process keeps and reads back what the documentation of prompt caching says it would.
    @MainActor
    static func claudeSelfTest(models: AppModels) async {
        var failed = 0
        func check(_ name: String, _ ok: Bool, _ got: Any = "") {
            if !ok { failed += 1 }
            print("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : " (got \(got))")")
        }

        // The rule alone, on a clock of its own.
        /// One conversation: the length of each question's text, whether the next one comes quickly, and what it
        /// costs in tokens at the plain price, with and without marks.
        func costs(first: Int, each: Int, quick: [Bool], model: String = "claude-opus-5-5", works: Bool = true, turnedDown: Bool = false) -> (marks: [Bool], plain: Double, paid: Double) {
            let cache = PromptCache(), service = MadeUpCache()
            service.works = works
            var now = ContinuousClock.now, messages: [ClaudeMessage] = [], marks: [Bool] = [], plain = 0.0, paid = 0.0
            for n in 0...quick.count {
                if n > 0 {
                    now += .seconds(quick[n - 1] ? 60 : 900)
                    messages.append(ClaudeMessage(role: "assistant", content: String(repeating: "a", count: each)))
                }
                messages.append(ClaudeMessage(role: "user", content: String(repeating: "q", count: n == 0 ? first : 60)))
                // An error first, then the same again, as when the fallback is not available to an account.
                if turnedDown { cache.turnedDown(cache.ask(model: model, effort: "low", system: "s", messages: messages, now: now)) }
                let request = cache.ask(model: model, effort: "low", system: "s", messages: messages, now: now)
                let usage = service.usage(setting: model, system: "s", messages: messages, marked: request.marked, now: now)
                cache.answered(request, usage: usage.fields)
                marks.append(request.marked)
                plain += usage.total
                paid += usage.price(read: model.contains("haiku") ? 0.1 : 0.05)
            }
            return (marks, plain, paid)
        }
        let sizes = [(12_000, 1_000), (5_000, 1_000), (12_000, 16_000), (12_000, 200), (50_000, 1_000)]
        var patterns: [[Bool]] = (0..<9).flatMap { n in (0..<(1 << n)).map { bits in (0..<n).map { bits >> $0 & 1 == 1 } } }
        for pace in 1...11 { for pause in 1...3 { patterns.append((0..<49).map { $0 % (pace + pause) < pace }) } }
        var worst = 0.0, firstMarked = false, slowMarked = false, tried = 0
        for quick in patterns {
            for (first, each) in sizes {
                for model in ["claude-opus-5-5", "claude-haiku-5-5"] {
                    let (marks, plain, paid) = costs(first: first, each: each, quick: quick, model: model)
                    worst = max(worst, paid / plain - 1)
                    firstMarked = firstMarked || marks[0]
                    slowMarked = slowMarked || zip(marks.dropFirst(), quick).contains { $0 && !$1 }
                    tried += 1
                }
            }
        }
        check("\(tried) conversations of 1 to 50 questions, none over 5% dearer than without marks", worst > 0 && worst <= 0.05, worst)
        check("a first question is never marked, nor one after a long pause", !firstMarked && !slowMarked)
        let twenty = costs(first: 12_000, each: 1_000, quick: Array(repeating: true, count: 19)), fifty = costs(first: 12_000, each: 1_000, quick: Array(repeating: true, count: 49))
        check("20 quick questions cost less than half, 50 less than a fifth", twenty.paid < twenty.plain / 2 && fifty.paid < fifty.plain / 5, (twenty.paid / twenty.plain, fifty.paid / fifty.plain))
        check("errors are not counted: the same marks when each question is sent twice", costs(first: 12_000, each: 1_000, quick: Array(repeating: true, count: 19), turnedDown: true).marks == twenty.marks)
        let broken = costs(first: 12_000, each: 1_000, quick: Array(repeating: true, count: 49), works: false)
        check("nothing read back when it should be: no more marks after the second", broken.marks.filter { $0 }.count == 2, broken.marks.filter { $0 }.count)

        // The real session and client. Requests to Claude's address are answered here and never leave the process.
        MadeUpClaude.reset()
        URLProtocol.registerClass(MadeUpClaude.self)
        defer { URLProtocol.unregisterClass(MadeUpClaude.self) }
        for _ in 0..<20 where models.monitor.latest == nil {
            await models.monitor.refreshNow()
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let snapshot = models.monitor.latest else { print("FAIL no snapshot"); return }
        let session = AnalysisSession()
        var model = "claude-opus-5-5"
        session.client = { AIClient(provider: .anthropic, apiKey: "made-up", model: model, effort: "low") }
        func settle() async { for _ in 0..<2_000 where session.isStreaming { try? await Task.sleep(for: .milliseconds(5)) } }
        // No two questions alike: a question asked again after an error carries new live figures too.
        var asked = 0
        func ask(_ count: Int) async {
            for _ in 0..<count {
                asked += 1
                session.ask("Is it normal that Photos has been \"indexing\" for this long? / é 日本 \(asked)", snapshot: snapshot)
                await settle()
            }
        }
        /// The marks of the requests since the last look, and whether each one began with the bytes of the one before.
        func look() -> (marks: [Bool], same: Bool, all: [MadeUpClaude.Seen]) {
            let all = MadeUpClaude.take()
            return (all.map(\.marked), zip(all, all.dropFirst()).allSatisfy { $1.messages.starts(with: $0.messages) && $1.rest == $0.rest }, all)
        }

        await ask(12)
        let run = look()
        check("12 quick questions: some first ones plain, then all marked", run.marks.count == 12 && !run.marks[0] && !run.marks[1] && run.marks.last == true && run.marks == run.marks.sorted { !$0 && $1 }, run.marks)
        check("each request begins with the bytes of the one before", run.same)
        check("and is read back once one is kept", zip(run.all, run.all.dropFirst()).allSatisfy { !$0.marked || $1.read > 0 })
        check("the mark is the only difference, and changes no text", run.all.allSatisfy { $0.keys.subtracting(["cache_control"]) == run.all[0].keys } && run.all.last?.mark == ["type": "ephemeral"])

        MadeUpClaude.dropsNext = true
        await ask(1)
        let dropped = { if case .failed = session.state { return true } else { return false } }()
        await ask(2)
        let after = look()
        check("a dropped answer, then on: the questions before it are still read back", dropped && after.all.count == 3 && after.all[1].read > 0 && after.all[2].read > 0, after.all.map(\.read))
        MadeUpClaude.refuses = ["fallbacks"]
        await ask(1)
        MadeUpClaude.refuses = []
        let again = look()
        check("asked again without the fallback: the same question, still marked", again.marks == [true, true] && again.all[0].messages == again.all[1].messages && again.all[1].read > 0, again.marks)
        session.reset()
        await ask(2)
        check("after Clear: a new conversation, plain", look().marks == [false, false])
        await ask(10)
        let onward = look().marks.last
        model = "claude-sonnet-5-5"
        await ask(2)
        let moved = look().marks
        check("another model has kept nothing: plain again", onward == true && moved == [false, false], moved)
        session.analyze(snapshot: snapshot, history: [])
        await settle()
        await ask(2)
        check("a check-up and the first questions after it: plain", look().marks == [false, false, false])

        // The mark itself refused, alone and together with the fallback, and errors that have nothing to do with it.
        model = "claude-opus-5-5"
        session.reset()
        MadeUpClaude.refuses = ["cache_control"]
        await ask(12)
        let refusal = look(), at = refusal.marks.firstIndex(of: true) ?? 0
        check("the mark refused: the same question answered plain, and no more marks", session.state == .done && session.turns.count == 12 && refusal.all.count == 13
            && refusal.marks.filter { $0 }.count == 1 && refusal.all[at].messages == refusal.all[at + 1].messages, refusal.marks)
        MadeUpClaude.refuses = []
        model = "claude-sonnet-5-5"
        await ask(10)
        let elsewhere = look().marks
        check("nor with another model in the same conversation", elsewhere.count == 10 && !elsewhere.contains(true), elsewhere)
        model = "claude-opus-5-5"
        for (order, wanted) in [(["fallbacks", "cache_control"], ["mark fallback", "mark", ""]), (["cache_control", "fallbacks"], ["mark fallback", "fallback", ""])] {
            session.reset()
            await ask(11)
            _ = look()
            MadeUpClaude.refuses = order
            await ask(1)
            MadeUpClaude.refuses = []
            let tries = look().all.map { [$0.marked ? "mark" : nil, $0.keys.contains("fallbacks") ? "fallback" : nil].compactMap { $0 }.joined(separator: " ") }
            let answered = session.state == .done
            await ask(1)
            check("\(order[0]) refused, then \(order[1]): one more try for each, then plain", answered && tries == wanted && look().marks == [false], tries)
        }
        session.reset()
        await ask(11)
        _ = look()
        (MadeUpClaude.refuses, MadeUpClaude.status) = (["messages"], 529)
        await ask(1)
        let busy = look().marks, told = session.state
        (MadeUpClaude.refuses, MadeUpClaude.status) = ([], 400)
        await ask(1)
        check("another error than 400: not tried again, and marks go on", busy == [true] && told == .failed(ClaudeError.http(529, "").localizedDescription) && look().marks == [true], (busy, told))
        MadeUpClaude.refuses = ["messages"]
        await ask(1)
        check("a 400 for another reason: tried once more, and that answer's error is shown", look().marks == [true, false] && session.state == .failed(ClaudeError.http(400, "messages: refused, 2").localizedDescription) && session.turns.count == 12, session.state)
        await ask(1)
        check("a 400 without a mark: not tried again", look().marks == [false] && session.state == .failed(ClaudeError.http(400, "messages: refused, 1").localizedDescription), session.state)
        MadeUpClaude.refuses = []

        do {
            for try await _ in session.client()!.stream(system: "s", messages: [ClaudeMessage(role: "user", content: "x")]) {}
        } catch { check("Explain's way of asking", false, error) }
        check("Explain is never marked", look().marks == [false])
        print(failed == 0 ? "all checks pass" : "\(failed) FAILED")
    }
}

/// What the documentation says prompt caching does with a request that is marked at its end.
private final class MadeUpCache {
    struct Usage {
        var plain = 0.0, written = 0.0, read = 0.0
        var total: Double { plain + written + read }
        var fields: [String: Any] { ["input_tokens": plain, "cache_creation_input_tokens": written, "cache_read_input_tokens": read] }
        /// In tokens at the plain price.
        func price(read share: Double) -> Double { plain + written * 1.25 + read * share }
    }

    var works = true
    /// When each kept beginning was last written or read.
    private var kept: [Int: ContinuousClock.Instant] = [:]

    func usage(setting: String, system: String, messages: [ClaudeMessage], marked: Bool, now: ContinuousClock.Instant) -> Usage {
        // Figures and names take more tokens than prose, so the snapshot counts for more than its length.
        // Each beginning is known by a hash of everything up to its end.
        var hasher = Hasher(), length = Double(system.utf8.count) / 4
        hasher.combine([setting, system])
        var beginnings: [(key: Int, tokens: Double)] = []
        for (n, message) in messages.enumerated() {
            hasher.combine([message.role, message.content])
            length += Double(message.content.utf8.count) / (n == 0 ? 3 : 4)
            beginnings.append((hasher.finalize(), length))
        }
        let total = length
        // Under 512 tokens nothing is kept, and no error is given.
        guard marked, total >= 512 else { return Usage(plain: total) }
        // It looks back over at most 20 positions, the marked one counted.
        let hit = !works ? nil : beginnings.suffix(20).last { kept[$0.key].map { now - $0 < .seconds(300) } ?? false }
        if let hit { kept[hit.key] = now }
        kept[beginnings[beginnings.count - 1].key] = now
        let read = hit?.tokens ?? 0
        return Usage(written: total - read, read: read)
    }
}

/// Answers for api.anthropic.com inside this process, so that no request leaves it.
private final class MadeUpClaude: URLProtocol {
    struct Seen {
        /// The messages as they were written in the request, without the closing bracket.
        let messages: Data
        /// Everything else that decides what is kept, and every field's name.
        let rest: NSDictionary
        let keys: Set<String>
        let mark: [String: String]?
        let read: Double
        var marked: Bool { mark != nil }
    }

    /// The next answer breaks off half way.
    nonisolated(unsafe) static var dropsNext = false
    /// A request with any of these fields gets `status`, and an error naming the first of them it has.
    nonisolated(unsafe) static var refuses: [String] = []
    nonisolated(unsafe) static var status = 400
    nonisolated(unsafe) private static var seen: [Seen] = []
    nonisolated(unsafe) private static var cache = MadeUpCache()
    private static let lock = NSLock()

    static func reset() { lock.withLock { (seen, cache) = ([], MadeUpCache()) } }
    static func take() -> [Seen] { lock.withLock { defer { seen = [] }; return seen } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == ClaudeClient.endpoint.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        if let stream = request.httpBodyStream {
            stream.open()
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let turns = body["messages"] as? [[String: String]] else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        var rest = body
        for key in ["messages", "cache_control", "fallbacks"] { rest[key] = nil }
        let setting = String(describing: (body["model"], (body["output_config"] as? NSDictionary)))
        let refused = Self.refuses.first { body[$0] != nil }
        var place = 0
        let usage = Self.lock.withLock {
            let mark = body["cache_control"] as? [String: String]
            let usage = refused != nil ? MadeUpCache.Usage() : Self.cache.usage(setting: setting, system: body["system"] as? String ?? "", messages: turns.map { ClaudeMessage(role: $0["role"] ?? "", content: $0["content"] ?? "") }, marked: mark != nil, now: .now)
            Self.seen.append(Seen(messages: Self.messages(in: data), rest: rest as NSDictionary, keys: Set(body.keys), mark: mark, read: usage.read))
            place = Self.seen.count
            return usage
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: refused == nil ? 200 : Self.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
        func send(_ event: [String: Any]) {
            guard let json = try? JSONSerialization.data(withJSONObject: event) else { return }
            client?.urlProtocol(self, didLoad: refused != nil ? json : Data("data: ".utf8) + json + Data("\n\n".utf8))
        }
        if let refused {
            send(["type": "error", "error": ["type": "invalid_request_error", "message": "\(refused): refused, \(place)"]])
        } else {
            send(["type": "message_start", "message": ["usage": usage.fields]])
            for word in ["**Photos** is ", "\"indexing\" é 日本.\n", "- Leave it. "] { send(["type": "content_block_delta", "delta": ["type": "text_delta", "text": word]]) }
            if Self.dropsNext {
                Self.dropsNext = false
                // Long enough for what came before to be read: an error overtakes it otherwise.
                Thread.sleep(forTimeInterval: 0.1)
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            send(["type": "message_delta", "delta": ["stop_reason": "end_turn"]])
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The bytes of the list of messages in a request, up to its closing bracket.
    private static func messages(in body: Data) -> Data {
        guard let start = body.range(of: Data("\"messages\":[".utf8)) else { return Data() }
        var depth = 1, quoted = false, escaped = false
        for index in start.upperBound..<body.endIndex {
            let byte = body[index]
            if escaped { escaped = false; continue }
            switch byte {
            case UInt8(ascii: "\\"): escaped = true
            case UInt8(ascii: "\""): quoted.toggle()
            case UInt8(ascii: "["), UInt8(ascii: "{"): if !quoted { depth += 1 }
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                if !quoted { depth -= 1 }
                if depth == 0 { return Data(body[start.upperBound..<index]) }
            default: break
            }
        }
        return Data()
    }
}
