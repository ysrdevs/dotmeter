import Foundation

extension DebugTools {
    /// `--self-test timeline`: a made-up day of every kind of change, saved every five minutes, and what the file and
    /// its journal hold compared with the store's own arrays. Then the journal cut at every line and at many places
    /// inside them, files that do not belong together, an older version in between, a damaged file, two copies of the
    /// app at once. On files of its own. DOTMETER_TEST_SEED=<n> repeats the day of an earlier run.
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
        store.save()
        store.waitForDisk()
        let first = stamp(day)
        check("the first save after an older version is a whole file with a stamp, and no journal", first != nil && journal(day) == nil)
        // What the store held at each save: the whole file, then one more for every line.
        var held = [store.file]
        for step in 1...288 {
            for _ in 0..<5 { minute(store) }
            change(store)
            // Mostly as it is saved while running; now and then as at quit.
            if step % 40 == 0 { store.saveNow() } else { store.save(); store.waitForDisk() }
            held.append(store.file)
        }
        print("tried: " + tried.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        check("every kind of change came up", tried.count == 6)
        let lines = journal(day) ?? Data()
        var ends = lines.indices.filter { lines[$0] == 0x0A }.map { $0 + 1 }
        check("a day is one whole file and a line for each save", stamp(day) == first && ends.count == 289, "\(ends.count) lines, \(lines.count) bytes")
        check("read back, it is what the store holds, to the last figure", read(day) == held.last, "\(store.minutes.count) minutes, \(store.events.count) events, \(store.energyDays.count) days")
        let week = RecordedWeek.load(from: day, demo: false)
        check("the command reads the same", week.minutes == store.minutes && week.events == store.events && week.recordingSince == store.recordingSince)

        guard let start = (try? Data(contentsOf: day)).flatMap({ try? JSONDecoder().decode(TimelineStore.File.self, from: $0) }) else { print("no file"); return }
        func cut(at length: Int) -> (file: TimelineStore.File, taken: Int?) {
            var file = start
            let taken = file.replay(lines.prefix(length))
            file.stamp = nil
            return (file, taken)
        }
        let opening = ends.removeFirst()
        var wrong = 0
        for (index, end) in ([opening] + ends).enumerated() {
            let got = cut(at: end)
            if got.taken != index || got.file != held[index] { wrong += 1 }
        }
        check("cut at any line's end it is what was held at that save, and can be added to", wrong == 0, "\(ends.count + 1) places, \(wrong) wrong")
        wrong = 0
        var places = [0, 1, opening - 1]
        for (from, to) in zip([opening] + ends, ends) { places += [from + 1, from + 1 + random(to - from - 1), to - 1] }
        for place in places {
            let got = cut(at: place), complete = ends.filter { $0 <= place }.count
            if got.taken != nil || got.file != held[complete] { wrong += 1 }
        }
        check("cut inside a line it is what was held before that line, and is not to be added to", wrong == 0, "\(places.count) places, \(wrong) wrong")
        wrong = 0
        for _ in 0..<300 {
            var bad = lines
            let place = random(bad.count)
            bad[place] = 0
            var file = start
            let taken = file.replay(bad)
            file.stamp = nil
            if taken != nil || file != held[ends.filter { $0 <= place }.count] { wrong += 1 }
        }
        check("a damaged byte ends it at the line before", wrong == 0, "300 places, \(wrong) wrong")

        let doubled = lines + lines.suffix(from: ends[ends.count - 2])
        var once = start
        let taken = once.replay(doubled)
        once.stamp = nil
        check("a line out of turn, from another copy of the app, is not taken", taken == nil && once == held.last)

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
        minute(next)
        change(next)
        next.saveNow()
        check("the next launch adds to the same journal, and quitting leaves the whole file alone", (try? Data(contentsOf: going)) == shape && (journal(going)?.count ?? 0) > lines.count && read(going) == next.file, "\((journal(going)?.count ?? 0) - lines.count) bytes")
        let torn = adopt("torn.json", journal: lines.prefix(ends[200] - 9))
        next = open(torn)
        let kept = next.minutes
        minute(next)
        next.saveNow()
        check("after a line cut short the whole file is written, with all that came before it", stamp(torn) != first && journal(torn) == nil && read(torn) == next.file && Array(next.minutes.prefix(kept.count)) == kept)
        // Minutes that have grown older than a week since the file was written.
        func aged(_ name: String, _ ages: [Int]) -> (url: URL, store: TimelineStore) {
            let url = root.appendingPathComponent(name), t = Int(Date().timeIntervalSince1970 / 60)
            var file = start
            file.minutes = ages.map { var minute = start.minutes[0]; minute.t = t - $0; return minute }
            put(file, url)
            let store = open(url)
            minute(store)
            store.saveNow()
            return (url, store)
        }
        let week7 = TimelineStore.keepMinutes
        let trimmed = aged("trimmed.json", [week7 + 9, week7 + 8, 50, 49])
        check("minutes that are too old go with a line of the journal", trimmed.store.minutes.count == 3 && stamp(trimmed.url) == first && read(trimmed.url) == trimmed.store.file)
        let jumbled = aged("jumbled.json", [70, week7 + 9, 50, 49])
        check("and with a whole file when they are not at the front", jumbled.store.minutes.count == 4 && stamp(jumbled.url) != first && read(jumbled.url) == jumbled.store.file)
        // A day later. The file's own date says so.
        let old = adopt("old.json", journal: lines)
        try? manager.setAttributes([.modificationDate: now.addingTimeInterval(-90_000)], ofItemAtPath: old.path)
        next = open(old)
        minute(next)
        next.saveNow()
        check("a quit adds its line however old the file is", stamp(old) == first && read(old) == next.file)
        for _ in 0..<2 { minute(next) }
        next.save()
        next.waitForDisk()
        check("a save while running writes a day-old file anew", stamp(old) != first && journal(old) == nil && read(old) == next.file)

        // MARK: Files that do not belong together

        let newer = try? Data(contentsOf: old)
        let stale = adopt("stale.json", journal: lines)
        try? newer?.write(to: stale)
        check("a new file beside the journal of the one before is read alone", read(stale) == next.file)
        next = open(stale)
        minute(next)
        next.saveNow()
        check("and the next save clears that journal away", journal(stale) == nil && read(stale) == next.file)
        let strange = adopt("strange.json", journal: (try? TimelineJournal.head(UUID().uuidString)).map { $0 + lines.dropFirst(opening) })
        check("an old file beside the journal of a newer one is read alone", read(strange) == held[0])

        // An older version knows nothing of the journal: it reads the file, records on, and writes it whole.
        let earlier = adopt("earlier.json", journal: lines)
        var theirs = start
        theirs.stamp = nil
        theirs.minutes.append(TimelineMinute(t: (theirs.minutes.last?.t ?? 0) + 3, cpu: 0.5, cpuPeak: 0.6, gpu: 0, memory: 0.1, temp: 50, fan: 0, netIn: 1, netOut: 1, power: 9, disk: 0))
        put(theirs, earlier)
        check("what an older version wrote is read as it is, without the journal it left behind", read(earlier) == theirs && RecordedWeek.load(from: earlier, demo: false).minutes == theirs.minutes)
        next = open(earlier)
        minute(next)
        next.saveNow()
        check("and recorded on from there", read(earlier) == next.file && journal(earlier) == nil && Array(next.minutes.dropLast()) == theirs.minutes.filter { $0.date > Date().addingTimeInterval(-7 * 86_400) })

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
        minute(next)
        next.saveNow()
        check("which is then added to like any other", read(hurt) == next.file && journal(hurt) != nil && names().filter { $0.hasPrefix("hurt.json.unreadable-") }.count == 2)

        // MARK: Two copies at once, a write that fails, clearing

        let shared = adopt("shared.json", journal: lines)
        let one = open(shared), two = open(shared)
        wrong = 0
        for step in 0..<40 {
            let writer = random(2) == 0 ? one : two
            for _ in 0..<2 { minute(writer) }
            change(writer)
            if step % 3 == 0 { writer.saveNow() } else { writer.save(); writer.waitForDisk() }
            if read(shared) != writer.file { wrong += 1 }
        }
        check("two copies on one file: it always holds what the last to save held, never a mix", wrong == 0, "40 saves, \(wrong) wrong")

        let blocked = adopt("blocked.json", journal: nil)
        try? manager.createDirectory(at: TimelineJournal.url(for: blocked).appendingPathComponent("in the way"), withIntermediateDirectories: true)
        next = open(blocked)
        minute(next)
        next.saveNow()
        check("with no journal to be had, every save is a whole file", read(blocked) == next.file && stamp(blocked) != first)

        let cleared = adopt("cleared.json", journal: lines)
        next = open(cleared)
        next.clear()
        next.waitForDisk()
        let left = names().filter { $0.hasPrefix("cleared.json") }
        check("clearing leaves nothing behind in either file", left == ["cleared.json"] && read(cleared) == next.file && next.file.minutes.isEmpty && next.file.events.isEmpty && next.energyDays.isEmpty)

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
            big.save()
            big.waitForDisk()
            if step % 24 == 0, read(full) != big.file { wrong += 1 }
        }
        let size = journal(full)?.count ?? 0
        check("a full file stays right through a day too", wrong == 0 && size > 0, "\(big.minutes.count) minutes, \(big.events.count) events, \(big.energyDays.count) days, \(size) bytes of journal")
        check("nothing half written is left lying about", !names().contains { $0.contains(".new-") })

        print("timeline: \(checks) checks, \(failed) failed")
    }
}
