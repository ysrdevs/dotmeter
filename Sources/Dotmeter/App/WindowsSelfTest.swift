import AppKit
import ObjectiveC

extension DebugTools {
    /// `Dotmeter --self-test windows`: every window and panel is opened, given the pointer, and closed, and has to
    /// be gone afterwards, looked at through weak references. The pointer is made up: the events macOS sends when
    /// it comes over a window are put in the app's own queue, and the real pointer stays where it is. Nothing here
    /// takes the keyboard or comes to the front.
    /// DOTMETER_WINDOW_CYCLES=<n> opens and closes the main window that many times instead, and says what the app
    /// weighs before, after the first, and after the last. DOTMETER_WINDOW_WALL=1 has the wall take its turn as well,
    /// which covers a screen for a moment.
    @MainActor
    static func windowsSelfTest(models: AppModels) async {
        // The size keeps the saved frame out of it.
        setenv("DOTMETER_WINDOW_SIZE", "1100x760", 1)
        stayBehind()
        let controller = StatusController(models: models)
        try? await Task.sleep(for: .seconds(2))
        var failed = 0
        func check(_ ok: Bool, _ what: String) {
            if !ok { failed += 1 }
            print("\(ok ? "ok  " : "FAIL") \(what)")
        }

        if let cycles = ProcessInfo.processInfo.environment["DOTMETER_WINDOW_CYCLES"].flatMap(Int.init) {
            let seen = SeenWindows()
            print(String(format: "before: %.1f MB", footprint()))
            for cycle in 1...max(1, cycles) {
                await openAndClose(seen, open: { controller.openMainWindow(nil) }, close: { $0.close() })
                if cycle == 1 || cycle == 10 || cycle == cycles {
                    try? await Task.sleep(for: .seconds(2))
                    print(String(format: "after %d: %.1f MB, %d windows still there", cycle, footprint(), seen.left))
                }
            }
            return
        }

        // The main window, by each of the ways it is closed.
        let closings: [(String, @MainActor (NSWindow) -> Void)] = [
            ("in code", { $0.close() }),
            ("by the red button", { $0.standardWindowButton(.closeButton)?.performClick(nil) }),
            ("by Command-W's action", { $0.performClose(nil) }),
        ]
        for (way, close) in closings {
            let seen = SeenWindows()
            for _ in 0..<2 { await openAndClose(seen, open: { controller.openMainWindow(nil) }, close: close) }
            await settle(seen)
            check(seen.count == 2 && seen.left == 0, "main window closed \(way), twice: \(seen.count) opened, \(seen.left) still there")
        }

        // It moves by its background while the pointer is over it, and only then.
        let main = SeenWindows()
        await openAndClose(main, open: { controller.openMainWindow(nil) }, over: { window in
            check(window.isMovableByWindowBackground, "the main window can be moved by its background with the pointer over it")
            // The controller leaves it alone while a button is down, and the button is the real one.
            for _ in 0..<50 where NSEvent.pressedMouseButtons != 0 { try? await Task.sleep(for: .milliseconds(100)) }
            pointer(.mouseExited, window)
            try? await Task.sleep(for: .seconds(0.2))
            check(!window.isMovableByWindowBackground, "and not once the pointer has left")
        }, close: { $0.close() })

        let update = SeenWindows()
        for _ in 0..<2 { await openAndClose(update, open: { controller.showUpdateWindow(quietly: true) }, close: { $0.close() }) }
        await settle(update)
        check(update.count == 2 && update.left == 0, "update window, twice: \(update.count) opened, \(update.left) still there")

        let card = SeenWindows()
        for _ in 0..<2 { await openAndClose(card, open: { WeekCardController.shared.show(models: models) }, close: { $0.close() }) }
        await settle(card)
        check(card.count == 2 && card.left == 0, "week card, twice: \(card.count) opened, \(card.left) still there")

        if !FloatingMeterController.shared.isOn {
            let meter = SeenWindows()
            for _ in 0..<2 { await openAndClose(meter, open: { FloatingMeterController.shared.show(models: models) }, close: { _ in FloatingMeterController.shared.hide() }) }
            await settle(meter)
            check(meter.count == 2 && meter.left == 0, "floating meter, twice: \(meter.count) shown, \(meter.left) still there")
        }

        if ProcessInfo.processInfo.environment["DOTMETER_WINDOW_WALL"] == "1" {
            let wall = SeenWindows()
            for _ in 0..<2 { await openAndClose(wall, open: { WallController.shared.open(models: models) }, close: { _ in WallController.shared.close() }) }
            await settle(wall)
            check(wall.count == 2 && wall.left == 0, "wall, twice: \(wall.count) opened, \(wall.left) still there")
        }

        // Settings keeps its one window, and the panel is one for every menu bar item: what matters is that there
        // are never more, and that the panel lets go of the area it showed before.
        let settings = SeenWindows()
        for _ in 0..<3 { await openAndClose(settings, open: { controller.openSettings(nil) }, close: { $0.close() }) }
        await settle(settings)
        check(settings.count == 1 && settings.left == 1, "Settings, three times: one window, kept")

        let panel = SeenWindows()
        let buttons = NSApp.windows.compactMap { $0.contentView.flatMap(itemButton) }
        for button in buttons + buttons {
            await openAndClose(panel, open: { button.performClick(nil) }, close: { _ in button.performClick(nil) })
        }
        await settle(panel)
        check(panel.count == 1 && panel.contents <= 1, "panels of \(buttons.count) menu bar items, twice each: \(panel.count) panel, \(panel.contents) of \(panel.shown) contents still there")
        print(failed == 0 ? "all checks pass" : "\(failed) FAILED")
    }

    /// Opens a window, sends the pointer over everything in it that asks to know, and closes it.
    @MainActor
    private static func openAndClose(_ seen: SeenWindows, open: @MainActor () -> Void, over: (@MainActor (NSWindow) async -> Void)? = nil, close: @MainActor (NSWindow) -> Void) async {
        let before = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        open()
        try? await Task.sleep(for: .seconds(0.3))
        guard let window = NSApp.windows.first(where: { $0.isVisible && !before.contains($0.windowNumber) }) else { return }
        seen.add(window)
        pointer(.mouseEntered, window)
        try? await Task.sleep(for: .seconds(0.2))
        await over?(window)
        close(window)
        try? await Task.sleep(for: .seconds(0.1))
    }

    /// A few turns of the run loop, up to three seconds: what macOS still holds after a close goes with those.
    @MainActor
    private static func settle(_ seen: SeenWindows) async {
        for _ in 0..<30 where seen.left > 0 { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// Puts the event in the queue that macOS would send for each tracking area in the window. It has to come out
    /// of the queue like a real one: that is where an exception on the way is caught, and what it held is lost.
    @MainActor
    private static func pointer(_ type: NSEvent.EventType, _ window: NSWindow) {
        func areas(_ view: NSView) -> [NSTrackingArea] { view.trackingAreas + view.subviews.flatMap(areas) }
        guard let content = window.contentView else { return }
        for area in areas(content.superview ?? content) where area.options.contains(.mouseEnteredAndExited) {
            let number = Int(bitPattern: Unmanaged.passUnretained(area).toOpaque())
            guard let event = NSEvent.enterExitEvent(with: type, location: NSPoint(x: content.bounds.midX, y: content.bounds.midY), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: number, userData: nil) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// For the length of this process, windows open without the app coming forward or taking the keyboard, so the
    /// test can run while someone is typing.
    @MainActor
    private static func stayBehind() {
        let activate: @convention(block) (NSApplication, Bool) -> Void = { _, _ in }
        let front: @convention(block) (NSWindow, AnyObject?) -> Void = { window, _ in window.orderFrontRegardless() }
        if let method = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.activate(ignoringOtherApps:))) {
            method_setImplementation(method, imp_implementationWithBlock(activate))
        }
        if let method = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:))) {
            method_setImplementation(method, imp_implementationWithBlock(front))
        }
    }

    @MainActor
    private static func itemButton(_ view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton { return button }
        for child in view.subviews { if let button = itemButton(child) { return button } }
        return nil
    }

    /// Megabytes, as Activity Monitor counts them.
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}

/// The windows a test has opened, and what they showed, without keeping any of it alive.
@MainActor
private final class SeenWindows {
    private let windows = NSHashTable<NSWindow>.weakObjects()
    private let views = NSHashTable<NSView>.weakObjects()
    /// How many different windows there were, and how many different contents.
    private(set) var count = 0
    private(set) var shown = 0

    func add(_ window: NSWindow) {
        if !windows.contains(window) { count += 1 }
        windows.add(window)
        if let content = window.contentView, !views.contains(content) {
            shown += 1
            views.add(content)
        }
    }

    var left: Int { windows.allObjects.count }
    var contents: Int { views.allObjects.count }
}
