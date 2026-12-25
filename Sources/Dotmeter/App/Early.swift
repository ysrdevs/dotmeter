import Foundation

/// Something slow the app needs at launch (a file, a question to macOS), started on another thread at once and
/// waited for only where its answer is needed.
final class Early<Value>: @unchecked Sendable {
    /// One at a time and in order: whoever asks for the answer comes after the work. Waiting this way also lends
    /// the work the priority of the thread that waits.
    private let queue = DispatchQueue(label: App.bundleID + ".early", qos: .userInitiated)
    private var value: Value?

    init(_ work: @escaping () -> Value) {
        queue.async { self.value = work() }
    }

    /// The answer. Waits for it if it is not there yet.
    func get() -> Value {
        let started = DispatchTime.now().uptimeNanoseconds
        let answer = queue.sync { value! }
        LaunchLog.waited(since: started)
        return answer
    }
}

/// Debug: DOTMETER_LOG_LAUNCH=1 prints how far the launch had come, in milliseconds since the process started, at
/// each step, and how long the main thread was held up making the models or waiting for something slow.
enum LaunchLog {
    static let on = ProcessInfo.processInfo.environment["DOTMETER_LOG_LAUNCH"] == "1"
    @MainActor private static var seen: Set<String> = []

    /// Prints a step the first time it is reached.
    @MainActor static func reached(_ step: String) {
        guard on, seen.insert(step).inserted else { return }
        say(step)
    }

    @MainActor static func time<Value>(_ what: String, _ work: () -> Value) -> Value {
        guard on else { return work() }
        let started = DispatchTime.now().uptimeNanoseconds
        let value = work()
        say(String(format: "made %@, main thread %.1f ms", what, Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6))
        return value
    }

    static func waited(since started: UInt64) {
        guard on, Thread.isMainThread else { return }
        say(String(format: "waited on the main thread %.1f ms", Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6))
    }

    private static func say(_ text: String) {
        print(String(format: "LAUNCH %7.1f ms: %@", Date().timeIntervalSince(processStart) * 1000, text))
        fflush(stdout)
    }

    private static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let time = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1e6)
    }()
}
