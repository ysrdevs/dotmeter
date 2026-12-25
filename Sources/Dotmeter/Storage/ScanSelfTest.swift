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

        /// Every folder in one pool, with walkers that dawdle at random.
        @Sendable func shared(_ groups: [[String]], sharing: Int, backlog: Int = 4) async -> [DirectoryWalker.Stats] {
            let pool = WalkPool(groups, sharing: sharing, backlog: backlog) { _, _, _, _ in }
            await withTaskGroup(of: Void.self) { group in
                for walker in 0..<pool.walkers {
                    group.addTask {
                        pool.work(as: walker) {
                            if Int.random(in: 0..<8) == 0 { usleep(.random(in: 1...400)) }
                            return false
                        }
                    }
                }
            }
            return pool.results().flatMap { $0 }
        }
        // As one group, so that everything is shared, and as a group each.
        for (sharing, backlog) in [(1, 4), (2, 1), (4, 4), (4, Int.max), (8, Int.max)] {
            var different = 0
            for round in 0..<20 {
                let got = await shared(round % 2 == 0 ? [paths] : paths.map { [$0] }, sharing: sharing, backlog: backlog)
                different += zip(got, alone).filter { text($0) != text($1) }.count
            }
            check("\(sharing) sharing, \(backlog == .max ? "every folder" : "up to \(backlog)") left to others: the same, in the same order", different == 0, "\(different) different")
        }

        // Nobody goes home while there may be work. There is one root, so the second walker finds nothing at first.
        var together = 0
        for _ in 0..<10 {
            let pool = WalkPool([[paths[2]]], sharing: 2, backlog: .max) { _, _, _, _ in }
            let count = Counter(), arrived = DispatchSemaphore(value: 0)
            await withTaskGroup(of: Void.self) { group in
                for walker in 0..<2 {
                    group.addTask {
                        var walked = false
                        arrived.signal()
                        pool.work(as: walker) {
                            if !walked {
                                walked = true
                                if count.increment() == 1 { for _ in 0..<2 { _ = arrived.wait(timeout: .now() + 1) }; usleep(20_000) }
                            }
                            return false
                        }
                    }
                }
            }
            if count.value == 2 { together += 1 }
        }
        check("no walker goes home while another may leave it something", together > 5, "\(together) of 10")

        // The scan as a whole: what it says on the way, and who counts what is shared between categories.
        let roots = Dictionary(uniqueKeysWithValues: zip(ids, paths.map { [$0] }))
        let first = await DiskStorageBackend.measure(roots) { _ in }
        var different = 0, falls = 0, unfinished = 0
        for round in 0..<12 {
            let log = ScanLog()
            let result = await DiskStorageBackend.measure(roots, sharing: [1, 2, 4][round % 3]) { log.add($0) }
            if text(result) != text(first) || !result.complete { different += 1 }
            falls += log.falls
            if log.furthest != 1 { unfinished += 1 }
        }
        check("a scan comes to the same every time", different == 0, "\(different) different")
        check("no figure goes back during a scan, and it ends at the whole", falls == 0 && unfinished == 0, "\(falls) \(unfinished)")
        let copies = first.children["documents"]?.first { $0.name == "Work" }?.bytes ?? .infinity
        check("what Apps and Documents share counts under Apps", first.bytes["apps"] ?? 0 >= 200_000 && copies < 200_000, copies)

        // Called off at any moment and started again: it says so itself, is silent afterwards, and the next is whole.
        var passedOff = 0, late = 0, spoiled = 0
        for round in 0..<30 {
            let log = ScanLog()
            let task = Task { await DiskStorageBackend.measure(roots) { log.add($0) } }
            usleep(UInt32(round * 100))
            task.cancel()
            let result = await task.value
            let heard = log.count
            if result.complete, text(result) != text(first) { passedOff += 1 }
            if text(await DiskStorageBackend.measure(roots) { _ in }) != text(first) { spoiled += 1 }
            if log.count != heard { late += 1 }
        }
        check("a scan that is called off never passes for a whole one", passedOff == 0, passedOff)
        check("nothing is heard from it afterwards, and the next scan is whole", late == 0 && spoiled == 0, "\(late) \(spoiled)")
        let never = WalkPool([paths], sharing: 1) { _, _, _, _ in }
        check("a folder nobody walked is not taken for an empty one", never.results()[0].allSatisfy { !$0.complete })
        let halted = WalkPool([[paths[2]]], sharing: 1) { _, _, _, _ in }
        var asked = 0
        halted.work(as: 0) { asked += 1; return asked > 1 }
        check("nor one that was left half-way", !halted.results()[0][0].complete && halted.results()[0][0].files > 0)

        await checkModel(check)

        // Folders and files that come and go while they are walked, at the top of a category and further down. All
        // the rest has to come out as it does in peace.
        let going = [base + "/documents/Going", base + "/documents/Many/3/Going"]
        func rest(_ stats: DirectoryWalker.Stats) -> String {
            var stats = stats
            let names = stats.children.map(\.name) + ["none"]
            let shared = stats.shared.map { "\($0.key) \($0.full) \($0.own) \(names[$0.child < 0 ? names.count - 1 : Int($0.child)])\n" }.joined()
            for index in stats.children.indices where ["Going", "Many"].contains(stats.children[index].name) { stats.bytes -= stats.children[index].bytes }
            stats.children.removeAll { ["Going", "Many"].contains($0.name) }
            (stats.files, stats.shared) = (0, [])
            return text(stats) + shared
        }
        let mover = Task.detached {
            while !Task.isCancelled {
                for path in going {
                    for i in 0..<12 {
                        try? FileManager.default.createDirectory(atPath: path + "/\(i)/x", withIntermediateDirectories: true)
                        FileManager.default.createFile(atPath: path + "/\(i)/x/file", contents: Data(count: 5000))
                    }
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
        var unsteady = 0
        for round in 0..<60 {
            let got = await shared([paths], sharing: [2, 4, 8][round % 3], backlog: .max)
            let files = got[2].files - alone[2].files
            if zip(got, alone).contains(where: { rest($0) != rest($1) || !$0.complete }) || !(0...24).contains(files) { unsteady += 1 }
        }
        mover.cancel()
        await mover.value
        check("what comes and goes during a walk leaves the rest as it is", unsteady == 0, unsteady)
        print(failed == 0 ? "all checks pass" : "\(failed) FAILED")
    }

    /// What the storage page does with a scan that left something out, and with a second Scan during the first.
    @MainActor
    private static func checkModel(_ check: (String, Bool, Any) -> Void) async {
        let disk = FaultyDisk()
        let storage = StorageModel(backend: disk, remembers: false)
        func scan() async {
            storage.scan()
            storage.scan()
            for _ in 0..<200 where storage.phase == .scanning { try? await Task.sleep(for: .milliseconds(20)) }
        }
        await scan()
        check("a second Scan during the first starts nothing", disk.scans == 1 && storage.phase == .ready, disk.scans)
        check("a whole scan is shown", storage.bytes["caches"] == 5e9 && storage.children["caches"]?.count == 1, storage.bytes)
        disk.complete = false
        await scan()
        check("one that left something out is not: no figures, nothing to clear, and it says why",
              storage.phase == .unscanned && storage.bytes.isEmpty && storage.children.isEmpty && storage.notice != nil, "\(storage.phase) \(storage.bytes)")
        disk.complete = true
        await scan()
        check("and the next whole one is", storage.phase == .ready && storage.bytes["caches"] == 5e9 && storage.notice == nil, storage.phase)
    }
}

/// A made-up disk for the self-test, whose scans can come back with something left out.
private final class FaultyDisk: StorageBackend, @unchecked Sendable {
    var complete = true
    var scans = 0
    var isDemo: Bool { false }
    func volume() -> StorageVolume { StorageVolume(capacity: 100e9, free: 50e9, name: "Made up") }
    func volumeDetails() -> VolumeDetails { VolumeDetails(reclaimable: 0, format: "APFS") }
    func scan(update: @escaping @Sendable (StorageScanUpdate) -> Void) async -> StorageScanResult {
        scans += 1
        update(StorageScanUpdate(id: "caches", bytes: 1e9, path: "", fraction: 0.5))
        let child = StorageChild(name: "made up", path: "/nowhere/made up", bytes: 5e9)
        return StorageScanResult(complete: complete, bytes: ["caches": 5e9], children: ["caches": [child]])
    }
    func clear(_ id: String, children: [StorageChild], update: @escaping @Sendable (_ path: String, _ freed: Double) -> Void) async -> Double { 0 }
    func remove(_ item: StorageChild, permanently: Bool, progress: @escaping @Sendable (Double) -> Void) async -> RemovalFailure? { nil }
}

/// Watches one scan's updates for the self-test.
private final class ScanLog: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [String: StorageScanUpdate] = [:]
    private(set) var falls = 0
    private var updates = 0
    var count: Int { lock.withLock { updates } }
    var furthest: Double { lock.withLock { latest.values.map(\.fraction).max() ?? 0 } }
    func add(_ update: StorageScanUpdate) {
        lock.withLock {
            updates += 1
            if let before = latest[update.id], update.bytes < before.bytes || update.fraction < before.fraction { falls += 1 }
            latest[update.id] = update
        }
    }
}
