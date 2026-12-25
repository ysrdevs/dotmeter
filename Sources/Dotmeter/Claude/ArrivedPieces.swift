import Foundation

/// The pieces of a streamed answer, with those that arrived while the last one was being shown joined into one.
/// Showing a piece takes the main thread some milliseconds, and a fast answer sends many in that time: handed on
/// one by one, each got a redraw of its own and the answer appeared long after it had arrived. Nothing waits for
/// company: a piece that finds the main thread free is handed on at once, by itself.
@MainActor
final class ArrivedPieces {
    /// The most text joined into one change, in bytes. Laying out 50,000 characters in one go held the window up
    /// for a third of a second; this much at a time, for about 50 ms.
    nonisolated static let most = 1_000

    private let waiting = Waiting()
    private let ticks: AsyncStream<Void>
    private let tick: AsyncStream<Void>.Continuation
    private let reader: Task<Void, Never>

    init(_ stream: AsyncThrowingStream<String, Error>) {
        (ticks, tick) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        reader = Task.detached(priority: .userInitiated) { [waiting, tick] in
            do {
                for try await piece in stream {
                    waiting.add(piece)
                    tick.yield()
                }
            } catch {
                waiting.fail(error)
            }
            tick.finish()
        }
    }

    /// Dropped before the end, by Stop or by another question: the request behind the stream is given up too.
    deinit { reader.cancel() }

    /// The next text to show, or nil at the end. An error is thrown once the text that came before it is out.
    func next() async throws -> String? {
        var iterator = ticks.makeAsyncIterator()
        while true {
            let ended = await iterator.next() == nil
            // Taken here, on the main thread, and not a moment earlier: whatever came in meanwhile is in it.
            let (text, more) = waiting.take(Self.most)
            if more { tick.yield() }
            if !text.isEmpty { return text }
            if ended {
                if let error = waiting.error { throw error }
                return nil
            }
        }
    }

    /// Filled by the reader, emptied by the main thread.
    private final class Waiting: @unchecked Sendable {
        private let lock = NSLock()
        private var pieces: [String] = []
        private var failure: Error?

        var error: Error? { lock.withLock { failure } }
        func add(_ piece: String) { lock.withLock { pieces.append(piece) } }
        func fail(_ error: Error) { lock.withLock { failure = error } }

        /// The oldest pieces, up to `most` bytes of them and at least one, and whether any are left.
        func take(_ most: Int) -> (text: String, more: Bool) {
            lock.withLock {
                var text = "", count = 0
                while count < pieces.count, count == 0 || text.utf8.count + pieces[count].utf8.count <= most {
                    text += pieces[count]
                    count += 1
                }
                pieces.removeFirst(count)
                return (text, !pieces.isEmpty)
            }
        }
    }
}
