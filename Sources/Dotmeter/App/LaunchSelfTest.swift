import Foundation

extension DebugTools {
    /// `--self-test launch`: what the app reads on other threads while it starts is all there the moment it is
    /// used, and a save at that moment loses nothing. On a full made-up timeline file of its own; the disk and the
    /// sensors are this Mac's, only read.
    @MainActor
    static func launchSelfTest() async {
        var checks = 0, failed = 0
        func check(_ name: String, _ passed: Bool, _ detail: @autoclosure () -> String = "") {
            checks += 1
            if !passed { failed += 1 }
            let extra = detail()
            print("\(passed ? "ok" : "FAILED") \(name)\(extra.isEmpty ? "" : " (\(extra))")")
        }

        let slow = Early { () -> Int in Thread.sleep(forTimeInterval: 0.2); return 7 }
        check("an answer that is slow to come is waited for, and can be asked for again", slow.get() == 7 && slow.get() == 7)

        // A full week, five years of the energy ledger, events, speed tests and crash reports.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("dotmeter-launch-\(getpid()).json")
        defer { try? FileManager.default.removeItem(at: path) }
        setenv("DOTMETER_TIMELINE_PATH", path.path, 1)
        let now = Date()
        let made = TimelineDemo.make()
        let days = (0..<1826).reversed().map { EnergyDay(day: TimelineStore.dayKey(now.addingTimeInterval(-Double($0) * 86_400)), wattHours: 900 + Double($0), minutes: 1300) }
        let full = TimelineStore.File(recordingSince: now.addingTimeInterval(-1826 * 86_400), minutes: Array(made.minutes.dropFirst(5)), events: made.events, speedTests: made.speedTests, days: days, crashReports: ["report": now])
        guard let data = try? JSONEncoder().encode(full), (try? data.write(to: path)) != nil else { print("could not write the test file"); return }

        // The app's own models, with a save as early as one can come. The speed tests are set to what they are, so
        // that there is something to save.
        let models = AppModels()
        check("the helper has not been asked about", models.uninstallHelper.state == .unknown, "\(models.uninstallHelper.state)")
        check("the disk's figures are there at once", models.storage.capacity > 0 && models.storage.usedBytes > 0, StorageModel.gb(models.storage.usedBytes))
        check("so are the speed tests", models.speed.results.map(\.id) == full.speedTests.map(\.id), "\(models.speed.results.count)")
        models.timeline.speedTests = models.timeline.speedTests
        models.timeline.saveNow()
        let saved = (try? Data(contentsOf: path)).flatMap { try? JSONDecoder().decode(TimelineStore.File.self, from: $0) }
        check("a save at once keeps every minute", saved?.minutes.map(\.t) == full.minutes.map(\.t), "\(saved?.minutes.count ?? 0) of \(full.minutes.count)")
        check("every event", saved?.events.map(\.id) == full.events.map(\.id), "\(saved?.events.count ?? 0) of \(full.events.count)")
        check("every day of the energy ledger", saved?.days?.map(\.day) == days.map(\.day) && saved?.days?.map(\.wattHours) == days.map(\.wattHours), "\(saved?.days?.count ?? 0) of \(days.count)")
        check("the speed tests and the crash reports", saved?.speedTests.count == full.speedTests.count && saved?.crashReports?.count == 1)
        models.uninstallHelper.refresh()
        check("the helper's state is known once asked for", models.uninstallHelper.state != .unknown, "\(models.uninstallHelper.state)")

        // The first sample takes over what the scan just read; one that comes later reads the sensors again.
        let first = ThermalSampler().sample()
        let sampler = ThermalSampler()
        try? await Task.sleep(for: .milliseconds(1100))
        let again = sampler.sample()
        let one = Dictionary(first.sensors.map { ($0.key, $0.celsius) }, uniquingKeysWith: { a, _ in a })
        let shared = again.sensors.filter { one[$0.key] != nil }
        let apart = shared.map { abs($0.celsius - (one[$0.key] ?? 0)) }.sorted()
        check("the first reading has the sensors a fresh one has", abs(first.sensors.count - again.sensors.count) <= max(4, again.sensors.count / 50) && shared.count >= again.sensors.count * 97 / 100, "\(first.sensors.count) and \(again.sensors.count), \(shared.count) in both")
        check("with their figures", apart.isEmpty || apart[apart.count / 2] < 3, String(format: "half within %.2f°, the most apart %.1f°", apart.isEmpty ? 0 : apart[apart.count / 2], apart.last ?? 0))
        check("a late first sample is not given the scan's figures", apart.isEmpty || apart.contains { $0 > 0 })

        print("launch: \(checks) checks, \(failed) failed")
    }
}
