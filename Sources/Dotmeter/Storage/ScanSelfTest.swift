import Foundation

extension DebugTools {
    /// `Dotmeter --self-test scan`: the walkers that share a scan come to what one walker comes to, in the same
    /// order, on a made-up tree in a temporary folder that is removed again. Nothing else is read.
    static func scanSelfTest() async {
        var failed = 0
        func check(_ name: String, _ ok: Bool, _ got: Any = "") {
            if !ok { failed += 1 }
            print("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : " (got \(got))")")
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("\(App.name)-scan-test-\(UUID().uuidString)").path
        let locked = base + "/documents/Locked", lockedDeep = base + "/apps/Set 0/inner/locked"
        defer {
            for path in [locked, lockedDeep] { chmod(path, 0o700) }
            try? fm.removeItem(atPath: base)
        }

        // Several names for one file and copies that share storage, within a folder, across folders and across
        // categories; two files of the same record size; links, a pipe, empty and locked folders, odd names, depth.
        func file(_ path: String, _ size: Int, reserved: Int64 = 0) {
            let full = base + "/" + path
            try? fm.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: full, contents: Data(repeating: 7, count: size))
            guard reserved > 0, let handle = FileHandle(forWritingAtPath: full) else { return }
            // Takes the space without writing it.
            var store = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: reserved, fst_bytesalloc: 0)
            _ = fcntl(handle.fileDescriptor, F_PREALLOCATE, &store)
            ftruncate(handle.fileDescriptor, off_t(reserved))
            try? handle.close()
        }
        func again(_ path: String, _ other: String, clone: Bool) {
            let from = base + "/" + path, to = base + "/" + other
            try? fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if clone { clonefile(from, to, 0) } else { link(from, to) }
        }
        file("apps/One.app/Contents/big.bin", 200_000)
        file("apps/Two.app/Contents/code.js", 3_000)
        for i in 0..<8 {
            file("apps/Set \(i)/inner/part-\(i).dat", 5_000 + i * 9_000)
            again("apps/Set \(i)/inner/part-\(i).dat", "apps/linked-\(i)", clone: false)
            again("apps/One.app/Contents/big.bin", "apps/Set \(i)/copy.bin", clone: true)
            again("apps/One.app/Contents/big.bin", "documents/Work/copies/\(i)/copy.bin", clone: true)
        }
        again("apps/Two.app/Contents/code.js", "documents/Work/code.js", clone: false)
        for name in ["one/first.mov", "two/second.mov", "three/third.mov"] { file("movies/\(name)", 10, reserved: 70_000_000) }
        for i in 0..<400 { file("documents/Many/\(i % 7)/\(i % 31)/\(i)/file.\(["json", "JPG", "mp3", "mov"][i % 4])", 100 + i * 31) }
        for name in ["Привет.heic", "日本語.png", "e\u{301}te\u{301}.m4a", "two\nlines.mp4", ".hidden", "ends in dot."] { file("documents/Names/\(name)", 2_000) }
        file("documents/" + (0..<40).map { "level \($0)" }.joined(separator: "/") + "/file", 1_000)
        for i in 0..<30 { try? fm.createDirectory(atPath: base + "/library/Empty \(i)/none", withIntermediateDirectories: true) }
        mkfifo(base + "/documents/Work/pipe", 0o600)
        symlink("..", base + "/documents/Work/round")
        symlink(base + "/apps", base + "/documents/apps")
        file("documents/Locked/file", 10)
        file("apps/Set 0/inner/locked/file", 10)
        for path in [locked, lockedDeep] { chmod(path, 0) }

        func text(_ stats: DirectoryWalker.Stats) -> String {
            "\(stats.bytes) \(stats.files) \(stats.denied) \(stats.photos) \(stats.videos) \(stats.songs) \(String(describing: stats.largestFile))\n"
                + stats.children.map { "\($0.name) \($0.bytes)\n" }.joined() + stats.shared.map { "\($0)\n" }.joined()
        }
        func text(_ result: StorageScanResult) -> String {
            "\(result.bytes.sorted { $0.key < $1.key }) \(result.details.sorted { $0.key < $1.key }) \(result.denied) \(result.sharedBytesSkipped) \(result.libraryBytes)"
                + result.children.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined()
        }
        /// Files and links as they are listed one by one, and the storage of each inode once.
        func plain(_ path: String) -> (files: Int, bytes: Int64) {
            var files = 0, bytes: Int64 = 0, seen = Set<UInt64>()
            for name in fm.enumerator(atPath: path)?.allObjects as? [String] ?? [] {
                var info = stat()
                guard lstat(path + "/" + name, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { continue }
                files += 1
                if seen.insert(info.st_ino).inserted { bytes += Int64(info.st_blocks) * 512 }
            }
            return (files, bytes)
        }

        // One walker, against figures worked out another way.
        let ids = ["apps", "movies", "documents", "library"]
        let paths = ids.map { base + "/" + $0 }
        let alone = paths.map { DirectoryWalker.walk($0, cancelled: { false }) { _, _ in } }
        for (id, stats) in zip(ids, alone) {
            check("\(id): one walker meets every file", stats.files == plain(base + "/" + id).files, stats.files)
        }
        check("\(ids[1]): and their storage", alone[1].bytes == plain(paths[1]).bytes && alone[1].bytes >= 210_000_000, alone[1].bytes)
        let order = alone[1].children.first.flatMap { try? fm.contentsOfDirectory(atPath: paths[1] + "/" + $0.name).first }
        check("of files of one size, the first met is the largest", order != nil && alone[1].largestFile?.name == order, alone[1].largestFile as Any)
        check("a locked folder at the top of a category is reported, one further down is not", alone.map(\.denied) == [false, false, true, false], alone.map(\.denied))
        check("every file that shares its storage is noticed", alone[0].shared.count == 8 * 2 + 1 + 9, alone[0].shared.count)

        // Shared out in different ways: with every folder left to somebody else, hardly any, and more hands than usual.
        for (walkers, backlog) in [(2, 1), (4, 4), (4, Int.max), (8, Int.max)] {
            var different = 0
            for _ in 0..<12 {
                let pool = WalkPool([paths], walkers: walkers, backlog: backlog) { _, _, _, _ in }
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<walkers { group.addTask { pool.work { false } } }
                }
                different += zip(pool.results()[0], alone).filter { text($0) != text($1) }.count
            }
            check("\(walkers) walkers, \(backlog == .max ? "every folder" : "up to \(backlog)") left to others: the same, in the same order", different == 0, "\(different) different")
        }

        // The scan as a whole: what it says on the way, and who counts what is shared between categories.
        let roots = Dictionary(uniqueKeysWithValues: zip(ids, paths.map { [$0] }))
        let first = await DiskStorageBackend.measure(roots) { _ in }
        var different = 0, falls = 0, unfinished = 0
        for _ in 0..<12 {
            let log = ScanLog()
            if text(await DiskStorageBackend.measure(roots) { log.add($0) }) != text(first) { different += 1 }
            falls += log.falls
            if log.furthest != 1 { unfinished += 1 }
        }
        check("a scan comes to the same every time", different == 0, "\(different) different")
        check("no figure goes back during a scan, and it ends at the whole", falls == 0 && unfinished == 0, "\(falls) \(unfinished)")
        let copies = first.children["documents"]?.first { $0.name == "Work" }?.bytes ?? .infinity
        check("what Apps and Documents share counts under Apps", first.bytes["apps"] ?? 0 >= 200_000 && copies < 200_000, copies)

        // Stopped before and during, and a folder that goes away while it is walked.
        let task = Task { await DiskStorageBackend.measure(roots) { _ in } }
        task.cancel()
        _ = await task.value
        check("a scan that is called off comes back", true)
        let gone = base + "/documents/Going"
        let mover = Task.detached {
            while !Task.isCancelled {
                for i in 0..<20 { try? FileManager.default.createDirectory(atPath: gone + "/\(i)/x", withIntermediateDirectories: true) }
                try? FileManager.default.removeItem(atPath: gone)
            }
        }
        var steady = true
        for _ in 0..<40 {
            let pool = WalkPool([paths], walkers: 4, backlog: .max) { _, _, _, _ in }
            await withTaskGroup(of: Void.self) { group in for _ in 0..<4 { group.addTask { pool.work { false } } } }
            let stats = pool.results()[0][2]
            steady = steady && stats.files == alone[2].files && stats.bytes == alone[2].bytes
        }
        mover.cancel()
        await mover.value
        check("a folder that comes and goes leaves the rest as it is", steady)
        print(failed == 0 ? "all checks pass" : "\(failed) FAILED")
    }
}

/// Watches one scan's updates for the self-test.
private final class ScanLog: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [String: StorageScanUpdate] = [:]
    private(set) var falls = 0
    var furthest: Double { lock.withLock { latest.values.map(\.fraction).max() ?? 0 } }
    func add(_ update: StorageScanUpdate) {
        lock.withLock {
            if let before = latest[update.id], update.bytes < before.bytes || update.fraction < before.fraction { falls += 1 }
            latest[update.id] = update
        }
    }
}
