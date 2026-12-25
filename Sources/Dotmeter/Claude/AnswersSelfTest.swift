import Foundation

extension DebugTools {
    /// `--self-test answers`: a streamed answer without a service. The blocks of a growing answer against a plain
    /// reading of the whole text at every step.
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
        /// Compared byte by byte: Swift calls two spellings of the same accented letter equal.
        func bytes(_ blocks: [MarkdownText.Block]) -> [[UInt8]] {
            blocks.map { block in
                switch block {
                case .paragraph(let s): return [1] + Array(s.utf8)
                case .bullet(let s): return [2] + Array(s.utf8)
                case .numbered(let n, let s): return [3] + Array(n.utf8) + [0] + Array(s.utf8)
                case .heading(let s): return [4] + Array(s.utf8)
                }
            }
        }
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
                    if bytes(blocks) != bytes(wanted) {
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
        while same, made < 2_000 {
            // Carriage returns take a path of their own, so most answers are made without them.
            let allowed = made % 4 == 0 ? bits : bits.filter { !$0.contains("\r") }
            same = grows((0..<(1 + random(40))).map { _ in allowed[random(allowed.count)] }.joined(), by: 1 + random(8), in: parser)
            made += 1
        }
        check("\(made) awkward answers, the same blocks at each of \(steps) steps", same && made == 2_000)

        // Markdown as a service may write it, also what the app does not draw specially: tables, code, quotes, nesting.
        let words = ["The", "processor", "is", "**7% busy**", "*quiet*", "`mds_stores`", "[a page](https://example.com/a_b)", "~~gone~~", "**Safari** and **Notes**", "**open", "1.2 GB", "50%", "C:\\Temp", "a|b", "café", "日本語", "👩‍👩‍👧", "&amp;", "<b>x</b>", "\\*not\\*", "—"]
        func sentence(_ most: Int) -> String { (0..<(1 + random(most))).map { _ in words[random(words.count)] }.joined(separator: " ") }
        func section() -> String {
            let indent = String(repeating: " ", count: random(3) * 2)
            switch random(12) {
            case 0: return String(repeating: "#", count: 1 + random(4)) + " " + sentence(4)
            case 1: return "| Name | Use |\n|:-----|----:|\n" + (0...random(4)).map { _ in "| \(sentence(2)) | \(random(100))% |" }.joined(separator: "\n")
            case 2: return "```swift\nlet a = [1, 2]\n\n    # not a heading\n- not a bullet\n1. nor a number\n```"
            case 3: return "    indented code\n\t- with a tab"
            case 4: return (0...random(5)).map { _ in indent + ["- ", "* ", "• ", "+ "][random(4)] + sentence(6) }.joined(separator: "\n")
            case 5: return (0...random(12)).map { indent + "\($0 + 1)\(random(2) == 0 ? "." : ")") " + sentence(5) }.joined(separator: "\n")
            case 6: return "- one\n  - two\n    1. three\n\n  still two\n- [x] done\n- [ ] not done"
            case 7: return "> " + sentence(6) + "\n> - quoted\n>\n> more"
            case 8: return ["---", "***", "* * *", "===", "**", "****", "** **"][random(7)]
            case 9: return "**" + sentence(3) + "**"
            case 10: return "$$\nx = 1\n$$\n<details>\n\n" + sentence(4) + "\n</details>"
            default: return (0...random(3)).map { _ in sentence(9) }.joined(separator: random(3) == 0 ? "  \n" : "\n")
            }
        }
        let before = steps
        var written = 0
        same = true
        while same, written < 300 {
            let ends = written % 10 == 9 ? "\r\n" : "\n"
            let text = (0...random(6)).map { _ in section() }.joined(separator: random(4) == 0 ? "\n" : "\n\n") + (random(2) == 0 ? "\n" : "")
            same = grows(text.replacingOccurrences(of: "\n", with: ends), by: 1 + random(30), in: parser)
            written += 1
        }
        check("\(written) answers of tables, lists, code, quotes and prose, the same at each of \(steps - before) steps", same && written == 300)

        // Every short text that can be made of these, so no order of line ends is left to chance.
        let signs = ["\r", "\n", " ", "-", "a", "\u{301}"]
        var short = [""], tried = 0
        same = true
        for _ in 0..<5 {
            short = short.flatMap { text in signs.map { text + $0 } }
            for text in short where same {
                for streaming in [true, false] {
                    tried += 1
                    // Reached in two pieces, so the first is what the parser remembers.
                    let parser = MarkdownParser()
                    let first = String(String.UnicodeScalarView(text.unicodeScalars.dropLast()))
                    _ = parser.blocks(first, streaming: true)
                    if bytes(parser.blocks(text, streaming: streaming)) != bytes(plainBlocks(streaming ? text + " ▍" : text)) {
                        print("     \(text.debugDescription), streaming \(streaming)")
                        same = false
                    }
                }
            }
        }
        check("every text of up to five carriage returns, line feeds, spaces and letters (\(tried))", same)

        // Another answer in the same place, straight away as long as the last one or longer.
        let swaps = ["One.\n\n- two\nthree", "Two!\n\n- two\nthree and more\n", "# Two\n\n- two\nthree and more\n1. four", "x", "", answer]
        check("another answer in place of the last one", swaps.allSatisfy { parser.blocks($0, streaming: true) == plainBlocks($0 + " ▍") })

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
