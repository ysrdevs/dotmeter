import Foundation

/// Measures many folders with a few threads. One thread for each category left a Scan waiting for the largest
/// category, and a thread mostly waits for the drive.
///
/// A walker takes a folder from the queue and goes through it as one walker would. When the queue runs low, it
/// leaves the next folder it meets to the queue instead of going in. What depends on the order (which name of a
/// shared file comes first, the first of two largest files) is put back afterwards in the order one walker would have
/// met it, so the result does not depend on who walked what.
final class WalkPool: @unchecked Sendable {
    /// Eight were no faster, and cost two to three times the processor time.
    static let usualWalkers = 4

    /// Something to walk: a root, or a folder found below one that was left to whoever is free.
    final class Piece {
        let root: Root
        let path: String
        /// How far below the root it is, and which of the root's children it is part of.
        let level: Int
        let child: Int32
        /// The root's volume. The root itself finds out.
        let device: dev_t?
        /// What the progress line says while it is walked.
        let display: String

        var stats = DirectoryWalker.Stats()
        /// The folders left to others, each with how many shared files this piece had met before it.
        var given: [(piece: Piece, sharedBefore: Int)] = []
        /// How many folders had been left to others when `stats.largestFile` was met.
        var givenBeforeLargest = 0

        init(root: Root, path: String, level: Int = 0, child: Int32 = -1, device: dev_t? = nil, display: String) {
            self.root = root
            self.path = path
            self.level = level
            self.child = child
            self.device = device
            self.display = display
        }
    }

    /// One folder to be measured as a whole.
    final class Root {
        let path: String
        let group: Group
        /// Its pieces that are waiting or being walked. Under the pool's lock.
        var open = 1

        init(path: String, group: Group) {
            self.path = path
            self.group = group
        }
    }

    /// The running total of roots that are shown as one figure.
    final class Group {
        let index: Int
        let lock = NSLock()
        var bytes: Int64 = 0
        // Shared files are counted in full the first time they are seen, so the running total looks right while
        // scanning; the final split between folders is settled by `DirectoryWalker.resolve` afterwards.
        var seen = Set<UInt64>()
        var lastTick = DispatchTime.now().uptimeNanoseconds

        init(index: Int) { self.index = index }
    }

    typealias Update = (_ group: Int, _ bytes: Int64, _ path: String, _ fraction: Double) -> Void

    let walkers: Int
    private let backlog: Int
    private let update: Update
    private let tops: [[Piece]]
    private let rootCount: Int
    private let done = Counter()

    private let condition = NSCondition()
    private var queue: [Piece]
    private var busy = 0
    private var stopped = false

    /// `groups` are the roots, one list for each running total. `backlog` is how many folders are kept waiting for a
    /// walker that runs out of work.
    init(_ groups: [[String]], walkers: Int = usualWalkers, backlog: Int = usualWalkers, update: @escaping Update) {
        self.walkers = walkers
        self.backlog = walkers > 1 ? backlog : 0
        self.update = update
        let tops = groups.enumerated().map { index, paths in
            let group = Group(index: index)
            return paths.map { Piece(root: Root(path: $0, group: group), path: $0, display: $0) }
        }
        self.tops = tops
        rootCount = max(1, tops.reduce(0) { $0 + $1.count })
        // The first root of every group, then the second of each, so that all the figures start moving early.
        queue = (0..<(tops.map(\.count).max() ?? 0)).flatMap { turn in tops.compactMap { turn < $0.count ? $0[turn] : nil } }
    }

    /// What each root came to, in the order they were given. Call when every walker is back.
    func results() -> [[DirectoryWalker.Stats]] { tops.map { $0.map(Self.joined) } }

    /// One walker's work. Returns when there is nothing left to walk, or soon after `cancelled` says so.
    func work(cancelled: () -> Bool) {
        var counter = 0
        while let piece = next() {
            let finished = DirectoryWalker.walk(piece, in: self, counter: &counter, cancelled: cancelled)
            close(piece, stop: !finished)
        }
    }

    private func next() -> Piece? {
        condition.lock(); defer { condition.unlock() }
        while !stopped {
            if !queue.isEmpty {
                busy += 1
                return queue.removeFirst()
            }
            // Whoever is still walking may yet leave something.
            if busy == 0 { return nil }
            condition.wait()
        }
        return nil
    }

    private func close(_ piece: Piece, stop: Bool) {
        condition.lock()
        busy -= 1
        if stop { stopped = true }
        if busy == 0 || stopped { condition.broadcast() }
        piece.root.open -= 1
        let rootDone = piece.root.open == 0
        condition.unlock()
        if rootDone {
            done.increment()
            progress(piece.root.group, path: piece.root.path, done: true)
        }
    }

    var isLow: Bool {
        condition.lock(); defer { condition.unlock() }
        return queue.count < backlog
    }

    func leave(_ piece: Piece) {
        condition.lock()
        queue.append(piece)
        piece.root.open += 1
        condition.signal()
        condition.unlock()
    }

    /// Adds to a running total and passes it on, but no more often than every 45 ms unless a root is `done`.
    /// Sent under the lock, so the figure never goes back.
    func progress(_ group: Group, bytes: Int64 = 0, shared: ArraySlice<DirectoryWalker.Shared> = [], path: @autoclosure () -> String, done rootDone: Bool = false) {
        group.lock.lock(); defer { group.lock.unlock() }
        group.bytes += bytes
        for item in shared { group.bytes += group.seen.insert(item.key).inserted ? item.full : item.own }
        if !rootDone {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now - group.lastTick > 45_000_000 else { return }
            group.lastTick = now
        }
        update(group.index, group.bytes, path(), Double(done.value) / Double(rootCount))
    }

    // MARK: Putting a root back together

    private static func joined(_ top: Piece) -> DirectoryWalker.Stats {
        var whole = top.stats
        whole.shared = []
        whole.largestFile = nil
        join(top, into: &whole)
        return whole
    }

    /// Adds what depends on the order from one piece and, at the places where they were left, the pieces below it.
    private static func join(_ piece: Piece, into whole: inout DirectoryWalker.Stats) {
        func meetLargest() {
            guard let file = piece.stats.largestFile, file.bytes > (whole.largestFile?.bytes ?? 0) else { return }
            whole.largestFile = file
        }
        var from = 0
        for (index, (part, sharedBefore)) in piece.given.enumerated() {
            whole.shared += piece.stats.shared[from..<sharedBefore]
            from = sharedBefore
            if piece.givenBeforeLargest == index { meetLargest() }
            whole.bytes += part.stats.bytes
            whole.files += part.stats.files
            whole.photos += part.stats.photos
            whole.videos += part.stats.videos
            whole.songs += part.stats.songs
            if part.stats.denied { whole.denied = true }
            whole.children[Int(part.child)].bytes += part.stats.bytes
            join(part, into: &whole)
        }
        whole.shared += piece.stats.shared[from...]
        if piece.givenBeforeLargest == piece.given.count { meetLargest() }
    }
}
