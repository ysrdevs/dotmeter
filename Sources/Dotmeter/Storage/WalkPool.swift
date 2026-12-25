import Foundation

/// Measures the folders of several groups at once, one walker for each group. That alone would leave a Scan waiting
/// for the largest category, so the last few walkers share what is left.
///
/// Each walker goes through its own group's roots one after the other. When it is done it goes home, until only
/// `sharing` are left. Those stay, and whoever is still walking leaves the next folder it meets to them instead of
/// going in. What depends on the order (which name of a shared file comes first, the first of two largest files) is
/// put back afterwards in the order one walker would have met it, so the result does not depend on who walked what.
final class WalkPool: @unchecked Sendable {
    /// How many share what is left: four, or fewer where the Mac has fewer cores. Eight were no faster than four, and
    /// cost two to three times the processor time.
    static let usualSharing = min(4, ProcessInfo.processInfo.activeProcessorCount)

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

    /// How many walkers to start, each with its own number from 0.
    let walkers: Int
    private let sharing: Int
    private let backlog: Int
    private let update: Update
    private let tops: [[Piece]]
    private let rootCount: Int
    private let done = Counter()

    private let condition = NSCondition()
    private var queue: [Piece]
    private var busy = 0
    /// Walkers that have not gone home, those that have yet to start among them.
    private var present: Int
    private var stopped = false

    /// `groups` are the roots, one list for each running total. `backlog` is how many folders are kept waiting for a
    /// walker that runs out of work.
    init(_ groups: [[String]], sharing: Int = usualSharing, backlog: Int = 4, update: @escaping Update) {
        walkers = max(sharing, groups.count)
        present = walkers
        self.sharing = sharing
        self.backlog = sharing > 1 ? backlog : 0
        self.update = update
        let tops = groups.enumerated().map { index, paths in
            let group = Group(index: index)
            return paths.map { Piece(root: Root(path: $0, group: group), path: $0, display: $0) }
        }
        self.tops = tops
        rootCount = max(1, tops.reduce(0) { $0 + $1.count })
        queue = tops.flatMap { $0 }
    }

    /// What each root came to, in the order they were given. Call when every walker is back. A root of which any part
    /// was not walked to its end is not `complete`.
    func results() -> [[DirectoryWalker.Stats]] { tops.map { $0.map(Self.joined) } }

    /// One walker's work. Returns when it is not needed any more, or soon after `cancelled` says so.
    func work(as walker: Int, cancelled: () -> Bool) {
        var counter = 0
        while let piece = next(for: walker) {
            if !cancelled() { DirectoryWalker.walk(piece, in: self, counter: &counter, cancelled: cancelled) }
            close(piece)
        }
    }

    private func next(for walker: Int) -> Piece? {
        condition.lock(); defer { condition.unlock() }
        while !stopped {
            let own = queue.firstIndex { $0.root.group.index == walker }
            if own == nil, present > sharing {
                present -= 1
                return nil
            }
            if !queue.isEmpty {
                busy += 1
                return queue.remove(at: own ?? 0)
            }
            // Whoever is still walking may yet leave something.
            if busy == 0 { return nil }
            condition.wait()
        }
        return nil
    }

    private func close(_ piece: Piece) {
        condition.lock()
        busy -= 1
        // Not walked to its end: the scan was called off.
        if !piece.stats.complete { stopped = true }
        if busy == 0 || stopped { condition.broadcast() }
        piece.root.open -= 1
        let rootDone = piece.root.open == 0 && !stopped
        condition.unlock()
        if rootDone {
            done.increment()
            progress(piece.root.group, path: piece.root.path, done: true)
        }
    }

    var isLow: Bool {
        condition.lock(); defer { condition.unlock() }
        return present <= sharing && queue.count < backlog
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
            if !part.stats.complete { whole.complete = false }
            whole.children[Int(part.child)].bytes += part.stats.bytes
            join(part, into: &whole)
        }
        whole.shared += piece.stats.shared[from...]
        if piece.givenBeforeLargest == piece.given.count { meetLargest() }
    }
}
