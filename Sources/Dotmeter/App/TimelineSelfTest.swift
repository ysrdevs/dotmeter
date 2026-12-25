import Foundation

extension DebugTools {
    /// `--self-test timeline`: a made-up day of every kind of change, saved every five minutes, and what the whole file
    /// and the small one beside it hold compared with the store's own arrays after every save. Then ten days with quits
    /// and crashes, the small file cut and damaged at every byte, files that do not belong together, an older version in
    /// between, files that cannot be read or written, the clock and the time zone changed, two copies of the app at once.
    /// On files of its own. DOTMETER_TEST_SEED=<n> repeats an earlier run.
    @MainActor
    static func timelineSelfTest(models: AppModels) async {
        var checks = 0, failed = 0
        func check(_ name: String, _ passed: Bool, _ detail: @autoclosure () -> String = "") {
            checks += 1
            if !passed { failed += 1 }
            let extra = detail()
            print("\(passed ? "ok" : "FAILED") \(name)\(extra.isEmpty ? "" : " (\(extra))")")
        }

        for _ in 0..<50 where models.monitor.latest == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let base = models.monitor.latest else { print("no reading"); return }
        let seed = ProcessInfo.processInfo.environment["DOTMETER_TEST_SEED"].flatMap(UInt64.init) ?? UInt64.random(in: 1...999_999)
        print("seed \(seed)")
        var state = seed
        func random(_ below: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(below))
        }

        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("dotmeter-timeline-\(getpid())", isDirectory: true)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let now = Date()

        // MARK: What the test does to a store, and reads back

        func open(_ url: URL) -> TimelineStore { TimelineStore(TimelineStore.Saved(reading: url)) }
        func small(_ url: URL) -> URL { TimelineDisk.recent(beside: url) }
        func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }
        func read(_ url: URL) -> TimelineStore.File? {
            var file = TimelineStore.Saved(reading: url).file
            file?.stamp = nil
            return file
        }
        func alone(_ data: Data?) -> TimelineStore.File? { data.flatMap { try? JSONDecoder().decode(TimelineStore.File.self, from: $0) } }
        func put(_ file: TimelineStore.File, _ url: URL) { try? JSONEncoder().encode(file).write(to: url) }
        /// A save as it is made while the app runs. `saveNow` is the one at a quit.
        func save(_ store: TimelineStore) { store.save(); store.waitForDisk() }
        func names(_ start: String = "") -> [String] { ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasPrefix(start) }.sorted() }

        var clock = now
        func minute(_ store: TimelineStore) {
            clock = clock.addingTimeInterval(60)
            var reading = base
            reading.timestamp = clock
            reading.cpu.total = Double(random(1000)) / 1000
            // Now and then nothing is known about the power, and that minute is not in the ledger.
            reading.power.system = random(20) == 0 ? nil : Double(30 + random(200)) + 0.1 * Double(random(10))
            store.record(reading)
        }
        func event(_ start: Date) -> TimelineEvent {
            let kind = TimelineEvent.Kind.allCases[random(TimelineEvent.Kind.allCases.count)]
            var event = TimelineEvent(kind: kind, start: start, summary: "Something, \"quoted\"\nand on a second line, \(random(1000))")
            if random(2) == 0 { event.apps = [.init(name: "Renderer", bundlePath: nil, cpu: Double(random(90)) / 7)] }
            if random(3) == 0 { event.end = start.addingTimeInterval(Double(random(900))) }
            return event
        }
        var tried: [String: Int] = [:]
        func change(_ store: TimelineStore) {
            func did(_ what: String) { tried[what, default: 0] += 1 }
            if random(4) == 0 { store.begin(event(clock)); did("new events") }
            if random(12) == 0 { store.begin(event(clock.addingTimeInterval(-Double(random(400_000))))); did("events put in out of order") }
            if random(3) == 0, !store.events.isEmpty {
                let index = random(4) == 0 ? random(store.events.count) : store.events.count - 1
                store.update(store.events[index].id) { $0.end = clock; $0.peakCelsius = Double(random(1000)) / 9; $0.count = random(5) }
                did("events changed")
            }
            if random(14) == 0, !store.events.isEmpty { store.remove(store.events[random(store.events.count)].id); did("events forgotten") }
            if random(24) == 0 { store.speedTests = store.speedTests.suffix(19) + [SpeedResult(date: clock, down: Double(random(1_000_000_000)) / 3, up: 1e7, responsiveness: nil, baseRTT: 12.5, interface: "en0")]; did("speed tests") }
            if random(24) == 0 { store.noteCrashReports(["report \(random(100_000))": clock, "old": now.addingTimeInterval(-20 * 86_400)], now: clock); did("crash reports") }
        }

        // MARK: A day, every save of it

        // Starting from a small file, so that everything the store held at every save can be kept.
        let day = root.appendingPathComponent("day.json")
        let made = TimelineDemo.make()
        clock = now.addingTimeInterval(-86_400)
        put(TimelineStore.File(recordingSince: now.addingTimeInterval(-90 * 86_400), minutes: Array(made.minutes.filter { $0.date < clock }.suffix(300)), events: Array(made.events.prefix(6)), speedTests: made.speedTests, days: [EnergyDay(day: "2025-01-01", wattHours: 1.1, minutes: 7)], crashReports: nil), day)
        let store = open(day)
        // A minute is only added, and there is only something to save, once the next has begun.
        minute(store)
        // What the store held after each save, and what the two files were.
        var held: [TimelineStore.File] = [], files: [(whole: Data?, small: Data?)] = [(bytes(day), nil)]
        var unlike = 0, both = 0, wholes: [Int] = []
        for index in 0..<288 {
            for _ in 0..<5 { minute(store) }
            change(store)
            save(store)
            held.append(store.file)
            files.append((bytes(day), bytes(small(day))))
            let was = files[index], now = files[index + 1]
            if now.whole != was.whole { wholes.append(index) }
            if (now.whole != was.whole) == (now.small != was.small) { both += 1 }
            let week = RecordedWeek.load(from: day, demo: false)
            if read(day) != store.file || week.minutes != store.minutes || week.events != store.events || week.recordingSince != store.recordingSince { unlike += 1 }
        }
        print("tried: " + tried.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        check("every kind of change came up", tried.count == 6)
        check("after every save the files read back as what the store holds, to the last figure, for the app and for the command", unlike == 0, "\(held.count) saves, \(unlike) unlike, \(store.minutes.count) minutes, \(store.events.count) events, \(store.energyDays.count) days")
        check("the whole file is written by the first save and by every twelfth after it", wholes == Array(stride(from: 0, to: 288, by: 12)), "\(wholes.count) times")
        // Each file is replaced in one step, so with one of them a save there is no state in between for a crash to leave.
        check("no save touches both files", both == 0, "\(both) did")

        // What 2.2.2 looks for in the file.
        struct Earlier: Codable, Equatable {
            var recordingSince: Date
            var minutes: [TimelineMinute]
            var events: [TimelineEvent]
            var speedTests: [SpeedResult]
            var days: [EnergyDay]?
            var crashReports: [String: Date]?
        }
        func earlier(_ data: Data?) -> Earlier? { data.flatMap { try? JSONDecoder().decode(Earlier.self, from: $0) } }
        func asEarlier(_ file: TimelineStore.File) -> Earlier { Earlier(recordingSince: file.recordingSince, minutes: file.minutes, events: file.events, speedTests: file.speedTests, days: file.days, crashReports: file.crashReports) }

        func adopt(_ name: String, _ files: (whole: Data?, small: Data?)) -> URL {
            let url = root.appendingPathComponent(name)
            for (data, url) in [(files.whole, url), (files.small, small(url))] {
                try? manager.removeItem(at: url)
                try? data?.write(to: url)
            }
            return url
        }
        // The app stopped short after any save of the day, then started again, or an older version started instead.
        var wrong = 0, short = 0, most = 0
        for index in held.indices {
            let url = adopt("stopped.json", files[index + 1]), old = earlier(bytes(url))
            if old != asEarlier(held[index / 12 * 12]) { short += 1 }
            most = max(most, held[index].minutes.count - (old?.minutes.count ?? 0))
            let next = open(url)
            if next.minutes != held[index].minutes || next.energyDays != held[index].days || next.events.map(\.id) != held[index].events.map(\.id) { wrong += 1 }
            guard index % 8 == 0 else { continue }
            minute(next)
            save(next)
            minute(next)
            save(next)
            if alone(bytes(url))?.minutes.count != next.minutes.count || read(url) != next.file { wrong += 1 }
        }
        check("stopped after any save, the next launch has all of it, and writes the whole file first", wrong == 0, "\(held.count) stops, \(wrong) wrong")
        check("an older version then has everything but the last hour at most", short == 0 && most == 55, "at most \(most) minutes short")

        // MARK: Ten days with quits and crashes, the clock and the time zone changed

        let clocks = root.appendingPathComponent("clocks.json"), zone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York") ?? zone
        clock = Calendar.current.startOfDay(for: now).addingTimeInterval(-600)
        var next = open(clocks)
        minute(next)
        wrong = 0
        var ends = 0
        for step in 1...2880 {
            switch step {
            case 100: clock = clock.addingTimeInterval(-86_400)
            case 300, 1500: clock = clock.addingTimeInterval(-3 * 3600)
            case 700: clock = clock.addingTimeInterval(3 * 86_400)
            // Ten to one in the morning, daylight time; the hour from one to two then comes twice.
            case 1000: clock = Date(timeIntervalSince1970: 1_793_508_600)
            case 2000: NSTimeZone.default = TimeZone(identifier: "Pacific/Auckland") ?? zone
            default: break
            }
            for _ in 0..<(random(30) == 0 ? 90 : 5) { minute(next) }
            change(next)
            save(next)
            let last = next.file
            if step % 25 == 0, read(clocks) != last { wrong += 1 }
            guard random(60) == 0 else { continue }
            // A quit keeps what came since the last save; a crash does not.
            ends += 1
            for _ in 0..<random(4) { minute(next) }
            let quit = random(2) == 0
            if quit { next.saveNow() }
            let kept = quit ? next.file : last
            if read(clocks) != kept || (quit && earlier(bytes(clocks)) != asEarlier(kept)) { wrong += 1 }
            next = open(clocks)
            // The store lets go of what is older than a week by the Mac's own clock, which this one has long left behind.
            if next.energyDays != kept.days || next.minutes != kept.minutes.filter({ $0.t >= Int(Date().timeIntervalSince1970 / 60) - TimelineStore.keepMinutes }) { wrong += 1 }
        }
        NSTimeZone.default = zone
        check("ten days of saves with quits, crashes, midnights, the clock set back and forward, the end of daylight saving and another time zone", wrong == 0 && ends > 20, "\(ends) stops, \(next.energyDays.count) days, \(wrong) wrong")

        // MARK: The small file cut and damaged

        let pair = files[288 - 6], big = held[288 - 7]
        guard let wholeBytes = pair.whole, let smallBytes = pair.small, let start = alone(wholeBytes) else { print("no files"); return }
        wrong = 0
        // Every place of a pair short enough to try them all.
        var few = start
        few.minutes = Array(start.minutes.suffix(30))
        few.events = Array(start.events.suffix(2))
        few.speedTests = Array(start.speedTests.suffix(1))
        let fewBytes = (try? JSONEncoder().encode(few)) ?? Data()
        let little = (try? JSONEncoder().encode(TimelineStore.File(recordingSince: now, minutes: Array(start.minutes.suffix(3)), events: few.events, speedTests: few.speedTests, days: Array((start.days ?? []).suffix(1)), crashReports: ["a": now], stamp: start.stamp))) ?? Data()
        for length in little.indices where TimelineStore.Saved(reading: adopt("cut.json", (fewBytes, Data(little.prefix(length))))).file != few { wrong += 1 }
        check("a small file cut at any length is not taken for a whole one, and the rest is all there", little.count > 500 && wrong == 0, "\(little.count) lengths, \(wrong) wrong")
        wrong = 0
        var asides = 0
        for place in little.indices {
            var bad = little
            bad[place] ^= UInt8(1 + random(255))
            let url = adopt("spoilt.json", (fewBytes, bad)), saved = TimelineStore.Saved(reading: url)
            // A figure may read as another figure, as in any file. What the whole file holds is not touched by it.
            if saved.file.map({ Array($0.minutes.prefix(few.minutes.count)) }) != few.minutes || saved.file?.days?.prefix((few.days?.count ?? 1) - 1) != few.days?.dropLast() { wrong += 1 }
            if !saved.unreadable.isEmpty { asides += 1 }
        }
        check("damaged at any byte it costs nothing of what the whole file holds", wrong == 0 && asides > little.count / 4, "\(little.count) places, \(wrong) wrong, \(asides) seen to be damaged")
        wrong = (0..<little.count).filter { alone(little.prefix($0)) != nil }.count
        check("nor is a whole file cut at any length ever taken for one", wrong == 0, "\(little.count) lengths, \(wrong) wrong")

        // MARK: Files that do not belong together

        check("the two files read back together", read(adopt("together.json", pair)) == big)
        let stale = adopt("stale.json", (files[288].whole, files[10].small))
        check("a whole file beside the small one of another is read alone", read(stale) == held[276] && RecordedWeek.load(from: stale, demo: false).minutes == held[276].minutes)

        // An older version knows nothing of the small file: it reads the whole one, records on, and writes that.
        var theirs = start
        theirs.stamp = nil
        theirs.minutes.append(TimelineMinute(t: (theirs.minutes.last?.t ?? 0) + 3, cpu: 0.5, cpuPeak: 0.6, gpu: 0, memory: 0.1, temp: 50, fan: 0, netIn: 1, netOut: 1, power: 9, disk: 0))
        let back = adopt("earlier.json", (nil, smallBytes))
        put(theirs, back)
        check("what an older version wrote is read as it is, without the small file it left behind", read(back) == theirs && RecordedWeek.load(from: back, demo: false).minutes == theirs.minutes)
        next = open(back)
        for _ in 0..<2 { minute(next); save(next) }
        check("and recorded on from there", read(back) == next.file && Array(next.minutes.prefix(theirs.minutes.count)) == theirs.minutes)
        next.saveNow()
        check("after a quit an older version reads everything", earlier(bytes(back)) == asEarlier(next.file))
        next.begin(event(clock))
        save(next)
        let without = earlier(bytes(back))
        next.saveNow()
        check("also when there was nothing new since the last save", without != asEarlier(next.file) && earlier(bytes(back)) == asEarlier(next.file))

        // MARK: Files that cannot be read

        func aside(_ name: String) -> URL? { names(name + ".unreadable-").first { !$0.hasSuffix(".recent") }.map { root.appendingPathComponent($0) } }
        func mode(_ url: URL) -> Int? { ((try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue }
        var broken = wholeBytes
        broken[broken.count / 2] = 0
        let hurt = adopt("hurt.json", (broken, smallBytes))
        next = open(hurt)
        check("nothing is moved or written by reading a damaged file", next.minutes.isEmpty && bytes(hurt) == broken && bytes(small(hurt)) == smallBytes)
        minute(next)
        next.saveNow()
        check("it is moved aside as it is, with the small one", aside("hurt.json").flatMap(bytes) == broken && aside("hurt.json").map(small).flatMap(bytes) == smallBytes)
        check("and a new one started", read(hurt) == next.file && next.minutes.count == 1)
        for _ in 0..<2 { minute(next); save(next) }
        check("which is then saved to like any other", read(hurt) == next.file && bytes(small(hurt)) != nil && names("hurt.json.unreadable-").count == 2)

        // Files the app may not read. What replaces them must be readable, or the next launch would be no better off.
        let barred = adopt("barred.json", pair)
        chmod(barred.path, 0)
        next = open(barred)
        minute(next)
        next.saveNow()
        check("a file it may not read is moved aside, and what is recorded is kept and can be read", next.minutes.count == 1 && read(barred) == next.file && aside("barred.json").flatMap(mode) == 0)
        if let hidden = aside("barred.json") { chmod(hidden.path, 0o600) }
        check("the file moved aside is as it was", aside("barred.json").flatMap(bytes) == wholeBytes && aside("barred.json").map(small).flatMap(bytes) == smallBytes)
        for (name, spoil) in [("shut.json", { chmod(small($0).path, 0) }), ("torn.json", { try? smallBytes.prefix(900).write(to: small($0)) })] as [(String, (URL) -> Void)] {
            let url = adopt(name, pair)
            chmod(url.path, 0o600)
            spoil(url)
            next = open(url)
            let had = next.minutes
            for _ in 0..<2 { minute(next); save(next) }
            check("so is a small file \(name == "shut.json" ? "it may not read" : "that is damaged"), and the whole one goes on, permissions and all", had == start.minutes && read(url) == next.file && mode(url) == 0o600 && names(name + ".unreadable-").count == 1)
        }

        // MARK: Files that cannot be written

        let blocked = adopt("blocked.json", (wholeBytes, nil))
        next = open(blocked)
        for _ in 0..<2 { minute(next) }
        save(next)
        try? manager.createDirectory(at: small(blocked).appendingPathComponent("in the way"), withIntermediateDirectories: true)
        wrong = 0
        for _ in 0..<4 { minute(next); save(next); if alone(bytes(blocked))?.minutes != next.minutes { wrong += 1 } }
        check("when the small file cannot be written, every save is a whole one", wrong == 0)
        let fixed = adopt("fixed.json", (wholeBytes, nil))
        next = open(fixed)
        for _ in 0..<2 { minute(next) }
        save(next)
        let before = bytes(fixed)
        chflags(fixed.path, UInt32(UF_IMMUTABLE))
        wrong = 0
        for _ in 0..<30 { minute(next); save(next); if read(fixed) != next.file { wrong += 1 } }
        minute(next)
        next.saveNow()
        check("when the whole file cannot be, the small one holds everything since, through the quit too", wrong == 0 && bytes(fixed) == before && read(fixed) == next.file)
        chflags(fixed.path, 0)
        // After a quit's save the minute under way is a new one, so it takes two for there to be something to save.
        for _ in 0..<2 { minute(next) }
        save(next)
        check("and the whole one is written as soon as it can be", alone(bytes(fixed))?.minutes == next.minutes)

        // Neither can be written, and then the app quits with nothing new since: the quit still has to try again.
        next.saveNow()
        try? manager.removeItem(at: small(fixed))
        try? manager.createDirectory(at: small(fixed).appendingPathComponent("in the way"), withIntermediateDirectories: true)
        next.begin(event(clock))
        chflags(fixed.path, UInt32(UF_IMMUTABLE))
        save(next)
        chflags(fixed.path, 0)
        let missed = read(fixed)?.events.count
        next.saveNow()
        check("a save that failed is made up for at the quit", missed == next.events.count - 1 && alone(bytes(fixed))?.events == next.events)

        // MARK: Two copies at once, a file taken away, clearing

        let shared = adopt("shared.json", pair)
        let one = open(shared), two = open(shared)
        wrong = 0
        for step in 0..<60 {
            let writer = random(3) == 0 ? one : two
            for _ in 0..<2 { minute(writer) }
            change(writer)
            if step % 7 == 0 { writer.saveNow() } else { save(writer) }
            if read(shared) != writer.file { wrong += 1 }
        }
        check("two copies on one file: it always holds what the last to save held, never a mix", wrong == 0, "60 saves, \(wrong) wrong")
        try? manager.removeItem(at: shared)
        for _ in 0..<2 { minute(one) }
        save(one)
        check("a file that was taken away is written again, whole", alone(bytes(shared))?.minutes == one.minutes)

        let cleared = adopt("cleared.json", pair)
        next = open(cleared)
        for _ in 0..<2 { minute(next); save(next) }
        next.clear()
        next.waitForDisk()
        check("clearing leaves nothing behind in either file", names("cleared.json") == ["cleared.json"] && read(cleared) == next.file && next.file.minutes.isEmpty && next.file.events.isEmpty && next.energyDays.isEmpty)
        for _ in 0..<2 { minute(next); save(next) }
        check("and nothing of it comes back", read(cleared) == next.file && next.minutes.count == 2)

        // MARK: A full week, five years of the ledger and as many events as are kept

        let full = root.appendingPathComponent("full.json")
        // It ends now and the day comes after it, so that a minute goes at the front for every new one.
        clock = now
        let days = (1..<1826).reversed().map { EnergyDay(day: TimelineStore.dayKey(now.addingTimeInterval(-Double($0) * 86_400)), wattHours: 900 + Double($0) / 3, minutes: 1300) }
        put(TimelineStore.File(recordingSince: now.addingTimeInterval(-1826 * 86_400), minutes: made.minutes, events: (0..<300).map { event(clock.addingTimeInterval(-Double(300 - $0) * 1800)) }, speedTests: made.speedTests, days: days, crashReports: [:]), full)
        next = open(full)
        minute(next)
        wrong = 0
        most = 0
        for step in 1...288 {
            for _ in 0..<5 { minute(next) }
            change(next)
            save(next)
            most = max(most, bytes(small(full))?.count ?? 0)
            if step % 13 == 0, read(full) != next.file || RecordedWeek.load(from: full, demo: false).minutes != next.minutes { wrong += 1 }
        }
        next.saveNow()
        check("a full file stays right through a day too, and the quit after it", wrong == 0 && most > 0 && read(full) == next.file && earlier(bytes(full)) == asEarlier(next.file), "\(next.minutes.count) minutes, \(next.events.count) events, \(next.energyDays.count) days, the small file at most \(most) bytes")

        print("timeline: \(checks) checks, \(failed) failed")
    }
}
