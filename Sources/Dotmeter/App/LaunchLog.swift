import Foundation

/// Debug: DOTMETER_LOG_LAUNCH=1 prints how far the launch had come, in milliseconds since the process started, at
/// each step, and how long the main thread was held up making the models.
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
