import Foundation

extension DebugTools {
    /// `--self-test timeline`: a made-up day of every kind of change, saved every five minutes, and what the file and
    /// its journal hold compared with the store's own arrays. Then the journal cut and damaged at every byte, files that
    /// do not belong together, an older version in between, a file that cannot be read, the clock and the time zone
    /// changed, two copies of the app at once. On files of its own. DOTMETER_TEST_SEED=<n> repeats the day of an earlier run.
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
        func journal(_ url: URL) -> Data? { try? Data(contentsOf: TimelineJournal.url(for: url)) }
        func read(_ url: URL) -> TimelineStore.File? {
            var file = TimelineStore.Saved(reading: url).file
            file?.stamp = nil
            return file
        }
        func stamp(_ url: URL) -> String? { TimelineStore.Saved(reading: url).file?.stamp }
        func put(_ file: TimelineStore.File, _ url: URL) { try? JSONEncoder().encode(file).write(to: url) }
        /// A save as it is made while the app runs. `saveNow` is the one at a quit.
        func save(_ store: TimelineStore) { store.save(); store.waitForDisk() }
        func names() -> [String] { ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }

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

        // MARK: A day, every line of it

        // Starting from a small file, so that every cut can be compared with everything the store then held.
        let day = root.appendingPathComponent("day.json")
        let made = TimelineDemo.make()
        clock = now.addingTimeInterval(-86_400)
        put(TimelineStore.File(recordingSince: now.addingTimeInterval(-90 * 86_400), minutes: Array(made.minutes.filter { $0.date < clock }.suffix(300)), events: Array(made.events.prefix(6)), speedTests: made.speedTests, days: [EnergyDay(day: "2025-01-01", wattHours: 1.1, minutes: 7)], crashReports: nil), day)
        let store = open(day)
        // A minute is only added, and there is only something to save, once the next has begun.
        for _ in 0..<2 { minute(store) }
        save(store)
        let first = stamp(day)
        check("the first save after an older version is a whole file with a stamp, and no journal", first != nil && journal(day) == nil)
        // What the store held at each save: the whole file, then one more for every line.
        var held = [store.file]
        for _ in 1...288 {
            for _ in 0..<5 { minute(store) }
            change(store)
            save(store)
            held.append(store.file)
        }
        print("tried: " + tried.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        check("every kind of change came up", tried.count == 6)
        let lines = journal(day) ?? Data()
        func ends(_ data: Data) -> [Int] { data.indices.filter { data[$0] == 0x0A }.map { $0 + 1 } }
        let marks = ends(lines)
        check("a day is one whole file and a line for each save", stamp(day) == first && marks.count == 288, "\(marks.count) lines, \(lines.count) bytes")
        check("read back, it is what the store holds, to the last figure", read(day) == held.last, "\(store.minutes.count) minutes, \(store.events.count) events, \(store.energyDays.count) days")
        let week = RecordedWeek.load(from: day, demo: false)
        check("the command reads the same", week.minutes == store.minutes && week.events == store.events && week.recordingSince == store.recordingSince)

        func whole(_ url: URL) -> TimelineStore.File? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(TimelineStore.File.self, from: $0) } }
        guard let start = whole(day) else { print("no file"); return }
        func replayed(_ start: TimelineStore.File, _ data: Data) -> (file: TimelineStore.File, last: Int?) {
            var file = start
            let last = TimelineJournal.replay(data, onto: start.stamp) { file.take($0) }
            file.stamp = nil
            return (file, last)
        }
        /// Whether a timeline is what was held in the end, but for what these lines alone can have told.
        func isAll(_ got: TimelineStore.File, of held: [TimelineStore.File], without lost: Set<Int>) -> Bool {
            guard let end = held.last else { return false }
            var minutes = held[0].minutes, days = Set<String>(), events = Set<UUID>(), speed = false, crashes = false
            for line in 1..<held.count {
                let was = held[line - 1], now = held[line]
                guard lost.contains(line) else { minutes += now.minutes[was.minutes.count...]; continue }
                for day in now.days ?? [] where was.days?.contains(day) != true { days.insert(day.day) }
                for event in now.events where !was.events.contains(event) { events.insert(event.id) }
                for event in was.events where !now.events.contains(where: { $0.id == event.id }) { events.insert(event.id) }
                if now.speedTests != was.speedTests { speed = true }
                if now.crashReports != was.crashReports { crashes = true }
            }
            return got.minutes == minutes && got.recordingSince == end.recordingSince
                && (got.days ?? []).filter { !days.contains($0.day) } == (end.days ?? []).filter { !days.contains($0.day) }
                && got.events.filter { !events.contains($0.id) } == end.events.filter { !events.contains($0.id) }
                && (speed || got.speedTests == end.speedTests) && (crashes || got.crashReports == end.crashReports)
        }
        /// The lines a change to the byte at this place spoils: its own, and the next if it held the two apart.
        func spoiled(_ place: Int, _ marks: [Int]) -> Set<Int> {
            let line = marks.filter { $0 <= place }.count + 1
            return marks.contains(place + 1) && line < marks.count ? [line, line + 1] : [line]
        }

        var wrong = 0
        for (index, end) in ([0] + marks).enumerated() {
            let got = replayed(start, lines.prefix(end))
            if got.last != index || got.file != held[index] { wrong += 1 }
        }
        check("cut at any line's end it is what was held at that save, and can be added to", wrong == 0, "\(marks.count + 1) places, \(wrong) wrong")
        wrong = 0
        for _ in 0..<400 {
            var bad = lines
            let place = random(bad.count)
            bad[place] ^= UInt8(1 + random(255))
            let got = replayed(start, bad)
            if got.last != nil || !isAll(got.file, of: held, without: spoiled(place, marks)) { wrong += 1 }
        }
        check("a damaged byte costs its own line and nothing after it", wrong == 0, "400 places, \(wrong) wrong")
        wrong = 0
        for _ in 0..<40 {
            // A block of the drive that never arrived reads as zeros.
            var bad = lines
            let from = random(bad.count / 4096) * 4096
            bad.replaceSubrange(from..<(from + 4096), with: Data(count: 4096))
            let lost = Set((from..<(from + 4096)).flatMap { spoiled($0, marks) })
            let got = replayed(start, bad)
            if got.last != nil || !isAll(got.file, of: held, without: lost) { wrong += 1 }
        }
        check("a block that never reached the drive costs the lines in it", wrong == 0, "40 blocks, \(wrong) wrong")
        var gap = lines
        gap.removeSubrange(marks[98]..<marks[99])
        let without = replayed(start, gap)
        check("a line that is missing altogether is noticed, and the rest kept", without.last == nil && isAll(without.file, of: held, without: [100]))
        let twice = replayed(start, lines + lines.suffix(from: marks[marks.count - 2]))
        check("a line out of turn, from another copy of the app, is not taken", twice.last == nil && twice.file == held.last)

        // The same on a journal short enough to try every byte of, and the whole file with it.
        let short = root.appendingPathComponent("short.json")
        clock = now.addingTimeInterval(-7200)
        put(TimelineStore.File(recordingSince: clock, minutes: [], events: Array(made.events.prefix(2)), speedTests: [], days: [], crashReports: nil), short)
        let little = open(short)
        for _ in 0..<2 { minute(little) }
        save(little)
        var littleHeld = [little.file]
        for step in 0..<8 {
            minute(little)
            if step % 2 == 0 { change(little) }
            save(little)
            littleHeld.append(little.file)
        }
        let few = journal(short) ?? Data(), fewMarks = ends(few)
        guard let littleStart = whole(short) else { print("no file"); return }
        wrong = 0
        for length in 0...few.count {
            let got = replayed(littleStart, few.prefix(length))
            // Without only its last byte, the end of the line, a line is still whole.
            let complete = fewMarks.filter { $0 <= length + 1 }.count, clean = length == 0 || fewMarks.contains(length)
            if got.last != (clean ? complete : nil) || got.file != littleHeld[complete] { wrong += 1 }
        }
        check("cut at every length there is, a journal gives the lines before the cut", fewMarks.count == 8 && wrong == 0, "\(few.count + 1) lengths, \(wrong) wrong")
        wrong = 0
        for place in few.indices {
            var bad = few
            bad[place] ^= UInt8(1 + random(255))
            let got = replayed(littleStart, bad)
            if got.last != nil || !isAll(got.file, of: littleHeld, without: spoiled(place, fewMarks)) { wrong += 1 }
        }
        check("damaged at every byte there is, it gives every other line", wrong == 0, "\(few.count) places, \(wrong) wrong")
        let all = (try? Data(contentsOf: short)) ?? Data()
        wrong = (0..<all.count).filter { (try? JSONDecoder().decode(TimelineStore.File.self, from: all.prefix($0))) != nil }.count
        check("a whole file cut at any length is never taken for a whole one", !all.isEmpty && wrong == 0, "\(all.count) lengths, \(wrong) wrong")

        // MARK: Going on after a stop

        func adopt(_ name: String, journal bytes: Data?) -> URL {
            let url = root.appendingPathComponent(name)
            try? manager.removeItem(at: TimelineJournal.url(for: url))
            try? Data(contentsOf: day).write(to: url)
            try? bytes?.write(to: TimelineJournal.url(for: url))
            return url
        }
        let going = adopt("going.json", journal: lines)
        var next = open(going)
        let shape = try? Data(contentsOf: going)
        for _ in 0..<2 { minute(next) }
        change(next)
        save(next)
        check("the next launch adds to the same journal", (try? Data(contentsOf: going)) == shape && (journal(going)?.count ?? 0) > lines.count && read(going) == next.file, "\((journal(going)?.count ?? 0) - lines.count) bytes")
        minute(next)
        next.saveNow()
        check("a quit leaves everything in the whole file, and no journal", stamp(going) != first && journal(going) == nil && read(going) == next.file)
        var spoilt = lines
        spoilt[marks[200] + 40] ^= 1
        for (name, bytes, lost) in [("torn.json", Data(lines.prefix(marks[200] - 9)), 201), ("spoilt.json", spoilt, 202)] {
            let url = adopt(name, journal: bytes)
            next = open(url)
            let kept = next.minutes
            for _ in 0..<2 { minute(next) }
            save(next)
            check("after a line \(name == "torn.json" ? "cut short" : "damaged") the whole file is written, with all that could be read", stamp(url) != first && journal(url) == nil && read(url) == next.file && Array(next.minutes.prefix(kept.count)) == kept && kept.count == (name == "torn.json" ? held[lost - 1].minutes.count : store.minutes.count - 5), "\(kept.count) of \(store.minutes.count) minutes")
        }
        // Minutes that have grown older than a week since the file was written, one of them out of its place.
        let aged = root.appendingPathComponent("aged.json"), t = Int(Date().timeIntervalSince1970 / 60)
        var past = start
        past.minutes = [TimelineStore.keepMinutes + 9, 70, TimelineStore.keepMinutes + 8, 50].map { var minute = start.minutes[0]; minute.t = t - $0; return minute }
        put(past, aged)
        next = open(aged)
        for _ in 0..<2 { minute(next) }
        save(next)
        check("minutes that are too old are left where they are and not read again", next.minutes.count == 3 && stamp(aged) == first && open(aged).minutes == next.minutes)
        // The file's own date: a day ago, and tomorrow, as after a clock was set back.
        for (name, off) in [("old.json", -90_000.0), ("ahead.json", 90_000.0)] {
            let url = adopt(name, journal: lines)
            try? manager.setAttributes([.modificationDate: now.addingTimeInterval(off)], ofItemAtPath: url.path)
            next = open(url)
            for _ in 0..<2 { minute(next) }
            save(next)
            check("a file from \(off < 0 ? "a day ago" : "after now") is written anew", stamp(url) != first && journal(url) == nil && read(url) == next.file)
        }

        // Across midnight, the clock set back and forward, the end of daylight saving, another time zone.
        let clocks = root.appendingPathComponent("clocks.json"), zone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York") ?? zone
        clock = Calendar.current.startOfDay(for: now).addingTimeInterval(-600)
        next = open(clocks)
        for _ in 0..<2 { minute(next) }
        save(next)
        let set = stamp(clocks)
        wrong = 0
        for step in 1...60 {
            switch step {
            case 10: clock = clock.addingTimeInterval(-86_400)
            case 20: clock = clock.addingTimeInterval(-3 * 3600)
            case 30: clock = clock.addingTimeInterval(3 * 86_400)
            // Ten to one in the morning, daylight time; the hour from one to two then comes twice.
            case 40: clock = Date(timeIntervalSince1970: 1_793_508_600)
            case 50: NSTimeZone.default = TimeZone(identifier: "Pacific/Auckland") ?? zone
            default: break
            }
            for _ in 0..<3 { minute(next) }
            change(next)
            save(next)
            if read(clocks) != next.file { wrong += 1 }
        }
        NSTimeZone.default = zone
        check("midnight, a clock set back or forward, the end of daylight saving and another time zone all read back as held", wrong == 0 && stamp(clocks) == set, "60 saves, \(next.energyDays.count) days, \(wrong) wrong")

        // MARK: Files that do not belong together

        // The two writes of a new whole file are its name and the end of the old journal. Whichever is all that reached
        // the drive, nothing is missing. (The old file with no journal is the one thing the order rules out.)
        let settled = adopt("settled.json", journal: lines)
        next = open(settled)
        next.saveNow()
        minute(next)
        next.saveNow()
        let newer = try? Data(contentsOf: settled)
        check("neither write made, the old file and its journal give everything", read(adopt("neither.json", journal: lines)) == held.last)
        check("both made, the new file does", read(settled) == next.file && journal(settled) == nil)
        let stale = adopt("stale.json", journal: lines)
        try? newer?.write(to: stale)
        check("a new file beside the journal of the one before is read alone", read(stale) == next.file)
        next = open(stale)
        for _ in 0..<2 { minute(next) }
        save(next)
        check("and the next save clears that journal away", journal(stale) == nil && read(stale) == next.file)
        let strange = adopt("strange.json", journal: lines)
        var other = start
        other.stamp = UUID().uuidString
        put(other, strange)
        check("an old file beside the journal of another is read alone", read(strange) == held[0])

        // What 2.2.2 looks for in the file.
        struct Earlier: Codable, Equatable {
            var recordingSince: Date
            var minutes: [TimelineMinute]
            var events: [TimelineEvent]
            var speedTests: [SpeedResult]
            var days: [EnergyDay]?
            var crashReports: [String: Date]?
        }
        func earlier(_ url: URL) -> Earlier? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Earlier.self, from: $0) } }
        func asEarlier(_ file: TimelineStore.File) -> Earlier { Earlier(recordingSince: file.recordingSince, minutes: file.minutes, events: file.events, speedTests: file.speedTests, days: file.days, crashReports: file.crashReports) }
        let left = adopt("left.json", journal: lines)
        check("after a crash an older version reads all but the journal", earlier(left) == asEarlier(held[0]))
        next = open(left)
        minute(next)
        next.saveNow()
        check("after a quit it reads everything", earlier(left) == asEarlier(next.file) && next.minutes.count == store.minutes.count + 1)

        // An older version knows nothing of the journal: it reads the file, records on, and writes it whole.
        let back = adopt("earlier.json", journal: lines)
        var theirs = start
        theirs.stamp = nil
        theirs.minutes.append(TimelineMinute(t: (theirs.minutes.last?.t ?? 0) + 3, cpu: 0.5, cpuPeak: 0.6, gpu: 0, memory: 0.1, temp: 50, fan: 0, netIn: 1, netOut: 1, power: 9, disk: 0))
        put(theirs, back)
        check("what an older version wrote is read as it is, without the journal it left behind", read(back) == theirs && RecordedWeek.load(from: back, demo: false).minutes == theirs.minutes)
        next = open(back)
        minute(next)
        next.saveNow()
        check("and recorded on from there", read(back) == next.file && journal(back) == nil && Array(next.minutes.dropLast()) == theirs.minutes.filter { $0.date > Date().addingTimeInterval(-7 * 86_400) })

        // MARK: A file that cannot be read

        let hurt = adopt("hurt.json", journal: lines)
        var bytes = (try? Data(contentsOf: hurt)) ?? Data()
        bytes[bytes.count / 2] = 0
        try? bytes.write(to: hurt)
        next = open(hurt)
        check("nothing is moved or written by reading it", next.minutes.isEmpty && (try? Data(contentsOf: hurt)) == bytes && journal(hurt) == lines)
        minute(next)
        next.saveNow()
        let aside = names().first { $0.hasPrefix("hurt.json.unreadable-") && !$0.hasSuffix(".journal") }.map { root.appendingPathComponent($0) }
        check("a damaged file is moved aside whole, with its journal", aside.flatMap { try? Data(contentsOf: $0) } == bytes && aside.flatMap(journal) == lines)
        check("and a new one started", read(hurt) == next.file && journal(hurt) == nil && next.minutes.count == 1)
        for _ in 0..<2 { minute(next) }
        save(next)
        check("which is then added to like any other", read(hurt) == next.file && journal(hurt) != nil && names().filter { $0.hasPrefix("hurt.json.unreadable-") }.count == 2)

        // Files the app may not read. What replaces them must be readable, or the next launch would be no better off.
        func mode(_ path: String) -> Int? { ((try? manager.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue }
        let barred = adopt("barred.json", journal: lines)
        chmod(barred.path, 0)
        next = open(barred)
        minute(next)
        next.saveNow()
        let hidden = names().first { $0.hasPrefix("barred.json.unreadable-") && !$0.hasSuffix(".journal") }.map { root.appendingPathComponent($0) }
        check("a file it may not read is moved aside, and what is recorded is kept and can be read", next.minutes.count == 1 && read(barred) == next.file && hidden.flatMap { mode($0.path) } == 0)
        if let hidden { chmod(hidden.path, 0o600) }
        check("the file moved aside is as it was", hidden.flatMap { try? Data(contentsOf: $0) } == shape && hidden.flatMap(journal) == lines)
        let shut = adopt("shut.json", journal: lines)
        chmod(shut.path, 0o600)
        chmod(TimelineJournal.url(for: shut).path, 0)
        next = open(shut)
        for _ in 0..<2 { minute(next) }
        save(next)
        check("so is a journal it may not read, and the file keeps its permissions", next.minutes.count == held[0].minutes.count + 1 && read(shut) == next.file && journal(shut) == nil && mode(shut.path) == 0o600 && names().contains { $0.hasPrefix("shut.json.unreadable-") && $0.hasSuffix(".journal") })

        // Whole files that were never finished: only one that is ours, old and nobody's is cleared away.
        let tidy = adopt("tidy.json", journal: nil)
        let strays = ["tidy.json.new-99991", "tidy.json.new-99992", "tidy.json.new-99993", "tidy.json.new-notes", "other.json.new-99991"]
        for name in strays {
            let file = root.appendingPathComponent(name)
            try? Data("half".utf8).write(to: file)
            if name != strays[2] { try? manager.setAttributes([.modificationDate: now.addingTimeInterval(-600)], ofItemAtPath: file.path) }
        }
        let busy = Darwin.open(root.appendingPathComponent(strays[1]).path, O_RDONLY)
        flock(busy, LOCK_EX)
        next = open(tidy)
        minute(next)
        next.saveNow()
        check("a file left half written is cleared away; one that is locked, new or not ours is not", names().filter(strays.contains) == strays.dropFirst().sorted())
        close(busy)
        for name in strays { try? manager.removeItem(at: root.appendingPathComponent(name)) }

        // MARK: Two copies at once, a write that fails, clearing

        let shared = adopt("shared.json", journal: lines)
        let one = open(shared), two = open(shared)
        wrong = 0
        for step in 0..<40 {
            let writer = random(2) == 0 ? one : two
            for _ in 0..<2 { minute(writer) }
            change(writer)
            if step % 3 == 0 { writer.saveNow() } else { save(writer) }
            if read(shared) != writer.file { wrong += 1 }
        }
        check("two copies on one file: it always holds what the last to save held, never a mix", wrong == 0, "40 saves, \(wrong) wrong")

        let blocked = adopt("blocked.json", journal: nil)
        try? manager.createDirectory(at: TimelineJournal.url(for: blocked).appendingPathComponent("in the way"), withIntermediateDirectories: true)
        next = open(blocked)
        for _ in 0..<2 { minute(next) }
        save(next)
        check("with no journal to be had, every save is a whole file", read(blocked) == next.file && stamp(blocked) != first)

        let cleared = adopt("cleared.json", journal: lines)
        next = open(cleared)
        next.clear()
        next.waitForDisk()
        check("clearing leaves nothing behind in either file", names().filter { $0.hasPrefix("cleared.json") } == ["cleared.json"] && read(cleared) == next.file && next.file.minutes.isEmpty && next.file.events.isEmpty && next.energyDays.isEmpty)

        // MARK: A full week, five years of the ledger and as many events as are kept

        let full = root.appendingPathComponent("full.json")
        // It ends now and the day comes after it, so that a minute goes at the front for every new one.
        clock = now
        let days = (1..<1826).reversed().map { EnergyDay(day: TimelineStore.dayKey(now.addingTimeInterval(-Double($0) * 86_400)), wattHours: 900 + Double($0) / 3, minutes: 1300) }
        put(TimelineStore.File(recordingSince: now.addingTimeInterval(-1826 * 86_400), minutes: made.minutes, events: (0..<300).map { event(clock.addingTimeInterval(-Double(300 - $0) * 1800)) }, speedTests: made.speedTests, days: days, crashReports: [:]), full)
        let big = open(full)
        wrong = 0
        for step in 1...288 {
            for _ in 0..<5 { minute(big) }
            change(big)
            save(big)
            // The file may still hold minutes the store has let go; what the store holds are the last of them.
            if step % 24 == 0, var got = read(full) {
                got.minutes = got.minutes.suffix(big.minutes.count)
                if got != big.file { wrong += 1 }
            }
        }
        let size = journal(full)?.count ?? 0
        check("a full file stays right through a day too", wrong == 0 && size > 0, "\(big.minutes.count) minutes, \(big.events.count) events, \(big.energyDays.count) days, \(size) bytes of journal")
        big.saveNow()
        check("and through the quit after it", read(full) == big.file && journal(full) == nil && earlier(full) == asEarlier(big.file))
        check("nothing half written is left lying about", !names().contains { $0.contains(".new-") })

        print("timeline: \(checks) checks, \(failed) failed")
    }
}
