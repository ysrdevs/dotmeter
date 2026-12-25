import SwiftUI

/// Renders the small markdown subset Claude is asked to use: paragraphs, bullets, numbered items, inline bold/italic.
struct MarkdownText: View {
    var text: String
    var streaming: Bool = false

    enum Block: Equatable {
        case paragraph(String)
        case bullet(String)
        case numbered(String, String)
        case heading(String)
    }

    /// Lives as long as the view does, so each new piece of an answer finds the lines before it already parsed.
    @State private var parser = MarkdownParser()

    var body: some View {
        let blocks = parser.blocks(text, streaming: streaming)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks.indices, id: \.self) { MarkdownBlock(block: blocks[$0]).equatable() }
        }
        .font(.system(size: 12.5))
        .lineSpacing(2.5)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One block. Compared by its text, so while an answer grows the blocks above its end are left as they are.
private struct MarkdownBlock: View, Equatable {
    var block: MarkdownText.Block

    var body: some View {
        switch block {
        case .paragraph(let s):
            inline(s)
        case .heading(let s):
            inline(s).fontWeight(.semibold).padding(.top, 2)
        case .bullet(let s):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("•").foregroundStyle(.secondary)
                inline(s)
            }
            .padding(.leading, 3)
        case .numbered(let n, let s):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(n).").foregroundStyle(.secondary).monospacedDigit()
                inline(s)
            }
            .padding(.leading, 1)
        }
    }

    private func inline(_ s: String) -> Text {
        if let attributed = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attributed)
        }
        return Text(s)
    }
}

/// Splits an answer into blocks. A streamed answer comes back whole with every piece, so what its finished lines
/// came to is kept and only the text after them is read again.
final class MarkdownParser {
    private struct Lines {
        var blocks: [MarkdownText.Block] = []
        /// The lines of a paragraph that has not ended yet.
        var paragraph: [String] = []

        mutating func flush() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
        }

        mutating func add(_ text: String) {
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
        }
    }

    /// The finished lines, each with its newline, and what they came to.
    private var read = "", done = Lines()

    func blocks(_ text: String, streaming: Bool) -> [MarkdownText.Block] {
        var all = Lines()
        // Only a growing answer is worth remembering. A finished one is read whole, and so is one with a carriage
        // return in it: "\r\n" is one character to Swift, and `add` decides what it ends.
        if streaming, !text.utf8.contains(13) {
            // A text that does not carry on from the last one is another answer.
            if !text.utf8.starts(with: read.utf8) { read = ""; done = Lines() }
            var rest = text.utf8.dropFirst(read.utf8.count)
            if let newline = rest.lastIndex(of: 10) {
                done.add(String(decoding: rest[..<newline], as: UTF8.self))
                read += String(decoding: rest[...newline], as: UTF8.self)
                rest = rest[rest.index(after: newline)...]
            }
            all = done
            all.add(String(decoding: rest, as: UTF8.self) + " ▍")
        } else {
            read = ""
            done = Lines()
            all.add(streaming ? text + " ▍" : text)
        }
        all.flush()
        return all.blocks
    }
}
