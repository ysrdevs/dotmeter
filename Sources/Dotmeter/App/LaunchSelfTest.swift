import Foundation

extension DebugTools {
    /// `--self-test launch`: a launch whose history is slow to read still has all of it before anything can be
    /// recorded, saved or cleared, and the first pass waits for the sensors to be open. On made-up timeline files of
    /// its own; the sensors are this Mac's, only read.
    @MainActor
    static func launchSelfTest() async {
        var checks = 0, failed = 0
        func check(_ name: String, _ passed: Bool, _ detail: @autoclosure () -> String = "") {
            checks += 1
            if !passed { failed += 1 }
            let extra = detail()
            print("\(passed ? "ok" : "FAILED") \(name)\(extra.isEmpty ? "" : " (\(extra))")")
        }

        // A full week, five years of the energy ledger, events, speed tests and a crash report.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dotmeter-launch-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        let made = TimelineDemo.make()
        let days = (1..<1826).reversed().map { EnergyDay(day: TimelineStore.dayKey(now.addingTimeInterval(-Double($0) * 86_400)), wattHours: 900 + Double($0), minutes: 1300) }
        let full = TimelineStore.File(recordingSince: now.addingTimeInterval(-1826 * 86_400), minutes: Array(made.minutes.dropFirst(5).dropLast(5)), events: made.events, speedTests: made.speedTests, days: days, crashReports: ["report": now])
        // Slow to read for real: a key the app does not know, holding a few million numbers it has to step over. A save
        // writes the file without it, which is how one is told from the other.
        guard var data = try? JSONEncoder().encode(full), data.last == UInt8(ascii: "}") else { print("could not make the test file"); return }
        data.removeLast()
        data.append(Data((",\"padding\":[" + String(repeating: "1234567,", count: 6_000_000) + "0]}").utf8))

        /// The app's own models, made over that history.
        func launch(_ name: String) -> (models: AppModels, path: URL, waited: Double) {
            let path = folder.appendingPathComponent(name)
            try? data.write(to: path)
            setenv("DOTMETER_TIMELINE_PATH", path.path, 1)
            let started = Date()
            let models = AppModels()
            return (models, path, Date().timeIntervalSince(started))
        }
        func saved(_ path: URL) -> TimelineStore.File? {
            guard let now = try? Data(contentsOf: path), now.count < data.count / 2 else { return nil }
            return try? JSONDecoder().decode(TimelineStore.File.self, from: now)
        }
        func whole(_ file: TimelineStore.File?) -> Bool {
            guard let file, let ledger = file.days else { return false }
            return Array(file.minutes.prefix(full.minutes.count)).map(\.t) == full.minutes.map(\.t) && file.events.map(\.id) == full.events.map(\.id)
                && Array(ledger.prefix(days.count)).map(\.day) == days.map(\.day) && Array(ledger.prefix(days.count)).map(\.wattHours) == days.map(\.wattHours)
                && file.speedTests.map(\.id) == full.speedTests.map(\.id) && file.crashReports?.count == 1
        }
        func counts(_ file: TimelineStore.File?) -> String {
            file.map { "\($0.minutes.count) minutes, \($0.events.count) events, \($0.days?.count ?? 0) days, \($0.speedTests.count) speed tests" } ?? "nothing saved"
        }

        // Quit as soon as it can be. The speed tests are set to what they are, so that there is something to save.
        let quit = launch("quit")
        check("the history was slow to come", quit.waited >= 0.1, String(format: "%.0f ms", quit.waited * 1000))
        check("the speed tests are there at once", quit.models.speed.results.map(\.id) == full.speedTests.map(\.id))
        quit.models.timeline.speedTests = quit.models.timeline.speedTests
        quit.models.timeline.saveNow()
        check("a quit at once keeps the whole history", whole(saved(quit.path)), counts(saved(quit.path)))

        // The first pass is asked for while the sensors are still being opened, and another at the same moment.
        async let one: Void = quit.models.monitor.refreshNow()
        async let two: Void = quit.models.monitor.refreshNow()
        _ = await (one, two)
        guard var reading = quit.models.monitor.latest else { print("no reading"); return }
        let again = Collectors().collect()
        check("the first pass waits for the sensors", reading.thermal.sensors.count >= again.thermal.sensors.count * 97 / 100 && reading.thermal.fans.count == again.thermal.fans.count && reading.cpu.perCore.count == again.cpu.perCore.count && !reading.processes.isEmpty, "\(reading.thermal.sensors.count) sensors, \(again.thermal.sensors.count) read again")

        // A minute recorded at once.
        let record = launch("record")
        reading.power.system = 60
        reading.timestamp = now
        record.models.timeline.record(reading)
        record.models.timeline.saveNow()
        let kept = saved(record.path)
        check("a minute recorded at once is added to it", whole(kept) && kept?.minutes.count == full.minutes.count + 1 && kept?.minutes.last?.t == Int(now.timeIntervalSince1970 / 60) && kept?.days?.count == days.count + 1, counts(kept))

        // Clear history at once: the week, the events and the ledger go, and what it does not clear stays.
        let clear = launch("clear")
        clear.models.timeline.clear()
        for _ in 0..<50 where saved(clear.path) == nil { try? await Task.sleep(for: .milliseconds(100)) }
        let cleared = saved(clear.path)
        check("clearing at once clears the history and nothing else", cleared?.minutes.isEmpty == true && cleared?.events.isEmpty == true && cleared?.days?.isEmpty == true && cleared?.speedTests.count == full.speedTests.count && cleared?.crashReports?.count == 1, counts(cleared))

        check("the helper has not been asked about", quit.models.uninstallHelper.state == .unknown, "\(quit.models.uninstallHelper.state)")
        quit.models.uninstallHelper.refresh()
        check("its state is known once asked for", quit.models.uninstallHelper.state != .unknown, "\(quit.models.uninstallHelper.state)")

        print("launch: \(checks) checks, \(failed) failed")
    }
}
