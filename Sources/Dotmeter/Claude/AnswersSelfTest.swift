import Foundation

extension DebugTools {
    /// `--self-test answers`: a streamed answer without a service. The blocks of a growing answer against a plain
    /// reading of the whole text at every step, and the joining of pieces that arrive faster than they are shown.
    @MainActor
    static func answersSelfTest() async {
        var failed = 0
        func check(_ name: String, _ ok: Bool, _ got: Any = "") {
            if !ok { failed += 1 }
            print("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : " (got \(got))")")
        }

        // The same answers on every run: the numbers come from a seed.
        var seed: UInt64 = 20_261_224
        func random(_ below: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(below))
        }
        var steps = 0
        /// Grows an answer piece by piece, cut between any two code points as a service may cut it, in one parser.
        func grows(_ text: String, by most: Int, in parser: MarkdownParser) -> Bool {
            let scalars = Array(text.unicodeScalars)
            var length = 0
            while true {
                var grown = String.UnicodeScalarView()
                grown.append(contentsOf: scalars[..<length])
                let part = String(grown)
                for streaming in [true, false] {
                    steps += 1
                    let blocks = parser.blocks(part, streaming: streaming), wanted = plainBlocks(streaming ? part + " ▍" : part)
                    if blocks != wanted {
                        print("     at \(length) of \(text.debugDescription), streaming \(streaming): \(blocks), not \(wanted)")
                        return false
                    }
                }
                if length == scalars.count { return true }
                length = min(scalars.count, length + 1 + random(most))
            }
        }

        let answer = "# The short version\n**What is busy**\nThe processor is **7% busy**, with\nno core pinned.\n\n- **Fans** are at their minimum.\n* *Photos* is indexing; `photoanalysisd` pauses when you work.\n  • One more\n1. Open **Processor**.\n12) Leave it alone.\n123. Not a list\n\n\nMemory is comfortable.\n"
        check("an ordinary answer, one character at a time", grows(answer, by: 1, in: MarkdownParser()))
        check("the same with Windows line ends", grows(answer.replacingOccurrences(of: "\n", with: "\r\n"), by: 1, in: MarkdownParser()))

        let bits = ["- ", "* ", "• ", "-", "1. ", "12) ", "123. ", "1", ".", "#", "## x", "**bold**", "**", "*", "a", "word ", " ", "  ", "\t",
                    "\n", "\n", "\n", "\n\n", "\r\n", "\r", "é", "e\u{301}", "\u{301}", "\u{200D}", "\u{FE0F}", "👩‍👩‍👧", "🇨🇦", "日本", "`c`", "*i*", "[a](b)", "▍", "\u{2028}", "\u{85}", "\u{0B}", "\u{A0}", "\0"]
        var same = true, made = 0
        // One parser for all of them, so each new answer also has to push out what is left of the one before.
        let parser = MarkdownParser()
        while same, made < 4_000 {
            // Carriage returns take a path of their own, so most answers are made without them.
            let allowed = made % 4 == 0 ? bits : bits.filter { !$0.contains("\r") }
            same = grows((0..<(1 + random(40))).map { _ in allowed[random(allowed.count)] }.joined(), by: 1 + random(8), in: parser)
            made += 1
        }
        check("\(made) awkward answers, the same blocks at each of \(steps) steps", same && made == 4_000)

        // Another answer in the same place, straight away as long as the last one or longer.
        let swaps = ["One.\n\n- two\nthree", "Two!\n\n- two\nthree and more\n", "# Two\n\n- two\nthree and more\n1. four", "x", "", answer]
        check("another answer in place of the last one", swaps.allSatisfy { parser.blocks($0, streaming: true) == plainBlocks($0 + " ▍") })

        // The pieces. `hold` keeps the main thread busy, as drawing does, while more arrive.
        struct Lost: Error {}
        func stream(_ pieces: [String], error: Error? = nil) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { continuation in
                for piece in pieces { continuation.yield(piece) }
                continuation.finish(throwing: error)
            }
        }
        func collect(_ pieces: ArrivedPieces) async -> (texts: [String], failed: Bool) {
            var texts: [String] = []
            do { while let text = try await pieces.next() { texts.append(text) } } catch { return (texts, true) }
            return (texts, false)
        }
        func hold(_ milliseconds: UInt32 = 60) { usleep(milliseconds * 1_000) }

        let many = (0..<5_000).map { "\($0) " }
        var pieces = ArrivedPieces(stream(many))
        hold()
        var got = await collect(pieces)
        check("5,000 waiting pieces come out in order, in a few goes", got.texts.joined() == many.joined() && got.texts.count < 100 && !got.failed, "\(got.texts.count) goes")
        check("and never more than the limit in one", got.texts.allSatisfy { $0.utf8.count <= ArrivedPieces.most }, got.texts.map(\.utf8.count).max() ?? 0)

        let long = String(repeating: "x", count: ArrivedPieces.most * 3)
        pieces = ArrivedPieces(stream(["a", long, "b"]))
        hold()
        got = await collect(pieces)
        check("a piece longer than the limit comes out whole", got.texts == ["a", long, "b"], got.texts.map(\.utf8.count))

        pieces = ArrivedPieces(stream(["one ", "two ", "three"], error: Lost()))
        hold()
        got = await collect(pieces)
        check("an error waits for the text that came before it", got.texts.joined() == "one two three" && got.failed, got)

        got = await collect(ArrivedPieces(stream([])))
        check("an empty answer ends", got.texts.isEmpty && !got.failed, got)
        got = await collect(ArrivedPieces(stream([], error: Lost())))
        check("and an error on its own is thrown", got.texts.isEmpty && got.failed, got)

        // A piece that finds the main thread free is not kept back for the next one.
        let (slow, sender) = AsyncThrowingStream<String, Error>.makeStream()
        pieces = ArrivedPieces(slow)
        var alone: [String] = []
        for piece in ["a", "b", "c"] {
            sender.yield(piece)
            if let text = try? await pieces.next() { alone.append(text) }
        }
        check("a piece is handed on by itself when nothing else waits", alone == ["a", "b", "c"], alone)

        // More than one change's worth waits and the service goes quiet: all of it still comes out, at once.
        for _ in 0..<1_000 { sender.yield("0123456789") }
        hold()
        let quiet = Task { @MainActor in
            var length = 0
            while length < 10_000, !Task.isCancelled, let text = try await pieces.next() { length += text.utf8.count }
            return length
        }
        let limit = Task { try await Task.sleep(for: .seconds(2)); quiet.cancel() }
        let shown = (try? await quiet.value) ?? 0
        limit.cancel()
        check("a long pile comes out without waiting for another piece", shown == 10_000 && !quiet.isCancelled, "\(shown) before the time ran out")

        // Stop, while the next piece is awaited and nothing has come: the wait ends, and so does the request behind it.
        let stopped = Task { @MainActor in try await pieces.next() }
        try? await Task.sleep(for: .milliseconds(20))
        stopped.cancel()
        let last = try? await stopped.value
        var closed = false
        pieces = ArrivedPieces(stream([]))
        for _ in 0..<100 where !closed {
            try? await Task.sleep(for: .milliseconds(10))
            if case .terminated = sender.yield("late") { closed = true }
        }
        check("stopping ends the wait and gives the request up", last == .some(nil) && closed, "\(String(describing: last)), closed \(closed)")
        print(failed == 0 ? "all checks pass" : "\(failed) FAILED")
    }

    /// The blocks of a whole text, read from the top: what the parser for growing answers has to come to.
    private static func plainBlocks(_ text: String) -> [MarkdownText.Block] {
        var blocks: [MarkdownText.Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
        }
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush(); continue }
            if let marker = ["- ", "* ", "• "].first(where: { line.hasPrefix($0) }) {
                flush()
                blocks.append(.bullet(String(line.dropFirst(marker.count))))
            } else if let match = line.firstMatch(of: #/^(\d{1,2})[.)]\s+(.*)$/#) {
                flush()
                blocks.append(.numbered(String(match.1), String(match.2)))
            } else if line.hasPrefix("#") {
                flush()
                blocks.append(.heading(line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4, !line.dropFirst(2).dropLast(2).contains("**") {
                flush()
                blocks.append(.heading(line))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }
}
