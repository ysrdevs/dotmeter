import Foundation

/// Which programs are waiting for connections, from `nettop`, the tool behind Activity Monitor's Network tab
/// and the one the per-app traffic already comes from. It names the process behind every listening TCP socket
/// without needing an administrator, the system's own included, which reading each process's sockets directly
/// cannot do. (`netstat` would be the obvious tool, and from a shell it is; run by an app, macOS hands it an
/// empty table.) Nothing is sent anywhere and no port is probed: this is what the kernel already knows.
final class PortSampler {
    struct Reading: Equatable {
        var port: Int
        var pid: Int32
        var process: String
        /// Bound to every address, or to one of this Mac's addresses on a network: other devices can reach it.
        var exposed: Bool
    }

    private static let tool = "/usr/bin/nettop"
    /// One sample, every TCP socket under its process, as CSV, numeric, with its state and nothing else: left to
    /// itself the tool works out every column for every socket, more than ten times the work, and with a thousand
    /// more sockets than usual it did not finish in the time it is given.
    static let stateOnly = everyColumn + ["-J", "state"]
    /// The way it was asked before that, for a macOS whose tool does not answer the short question as expected.
    static let everyColumn = ["-L", "1", "-n", "-x", "-m", "tcp"]
    /// The tool lists 3,073 sockets at the most, the newest, sometimes a hundred or two fewer, and does not say that
    /// it left any out. The first to go are the ones that have been listening the longest, the system's own among
    /// them. Nothing in the answer gives it away but its length, so a long one is not believed, well before that.
    static let mostSockets = 2000
    private static let firewallTool = "/usr/libexec/ApplicationFirewall/socketfilterfw"
    private var readings: [Reading] = []
    private var sampledAt = Date.distantPast
    private var firewall: Bool?
    private var firewallAt = Date.distantPast
    private(set) var available = true
    private var failures = 0
    private var retryAt = Date.distantPast
    private let read: ([String]) -> String?
    private let clock: () -> Date

    /// The self-test puts a made-up tool and clock in place of the real ones.
    init(read: @escaping ([String]) -> String? = { PortSampler.run(PortSampler.tool, $0) }, clock: @escaping () -> Date = { Date() }) {
        self.read = read
        self.clock = clock
    }

    /// The listeners, read again if the last reading is older than `seconds`. Nil until one has worked, and again
    /// once the last that did is half a minute old: who can reach this Mac is not something to be out of date about.
    ///
    /// Everything else on screen waits while the tool runs, up to three seconds if it hangs. So after a failure it
    /// is left alone for `seconds`, and from the third in a row for a minute, until it answers again.
    func sample(every seconds: Double) -> [Reading]? {
        let now = clock()
        if now.timeIntervalSince(sampledAt) >= seconds - 0.2, now >= retryAt {
            if let found = list(now) {
                readings = found
                sampledAt = now
                failures = 0
                available = true
            } else {
                failures += 1
                if failures >= 3 { available = false }
                retryAt = clock().addingTimeInterval(available ? seconds : 60)
            }
        }
        return now.timeIntervalSince(sampledAt) < 30 ? readings : nil
    }

    /// The listeners as the tool gives them, read twice when the first answer may be short. About one answer in a
    /// hundred leaves out the hundred oldest sockets or so, whichever way the tool is asked, and nothing in it says
    /// so. So a listener that is gone since the last list has to be gone from two answers running, and a list with
    /// none before it to hold it against is made of two.
    ///
    /// An answer that is not the one asked for (an error, nothing, another layout) is asked for again the old way,
    /// once, and taken as it comes. A tool that hangs is not asked again.
    private func list(_ now: Date) -> [Reading]? {
        guard let text = read(Self.stateOnly) else { return nil }
        guard let found = Self.parse(text) else { return read(Self.everyColumn).flatMap(Self.parse).flatMap(Self.whole) }
        guard let first = Self.whole(found) else { return nil }
        if now.timeIntervalSince(sampledAt) < 30, Self.merged(first, readings) == first { return first }
        return read(Self.stateOnly).flatMap(Self.parse).flatMap(Self.whole).map { Self.merged(first, $0) }
    }

    /// The listeners of an answer, or nil if it is so long that some may be missing: a list this cannot vouch for
    /// must not pass for a Mac where nothing is listening.
    static func whole(_ answer: (listeners: [Reading], sockets: Int)) -> [Reading]? {
        answer.sockets < mostSockets ? answer.listeners : nil
    }

    /// What either list has. A port one of them has as reachable is reachable.
    static func merged(_ one: [Reading], _ other: [Reading]) -> [Reading] {
        var all: [String: Reading] = [:]
        for reading in one + other {
            all["\(reading.pid):\(reading.port)", default: reading].exposed = reading.exposed || all["\(reading.pid):\(reading.port)"]?.exposed == true
        }
        return all.values.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }

    /// Whether the macOS firewall is on, asked of its own tool at most once a minute. Nil if it would not say.
    func firewallOn() -> Bool? {
        let now = Date()
        if now.timeIntervalSince(firewallAt) >= 60 {
            firewallAt = now
            firewall = Self.run(Self.firewallTool, ["--getglobalstate"]).flatMap(Self.parseFirewall)
        }
        return firewall
    }

    static func parseFirewall(_ text: String) -> Bool? {
        guard let range = text.range(of: "State = ") else { return nil }
        return text[range.upperBound...].first.flatMap { $0.wholeNumberValue }.map { $0 != 0 }
    }

    /// One entry per process and port: the IPv4 and IPv6 sockets of one listener are the same thing to a person.
    ///
    /// The tool prints a row for each process ("launchd.1,,") followed by a row for each of its sockets
    /// ("tcp4 *:22<->*:*,Listen,"). With every column, the time comes before the name, and the
    /// interface between the name and the state. IPv4 writes the port after a colon, IPv6 after a dot. Nil if the heading is neither:
    /// a layout this cannot read must not pass for a Mac where nothing is listening.
    static func parse(_ text: String) -> (listeners: [Reading], sockets: Int)? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let heading = lines.first else { return nil }
        let stateOnly = heading == ",state,"
        guard stateOnly || heading.hasPrefix("time,,interface,state,") else { return nil }
        var found: [String: Reading] = [:]
        var owner: (name: String, pid: Int32)?
        var sockets = 0
        for line in lines.dropFirst() {
            let what: Substring, state: Substring
            if stateOnly {
                // Taken apart from the end, because a process name may hold commas.
                guard line.last == ",", let comma = line.dropLast().lastIndex(of: ",") else { continue }
                (what, state) = (line[..<comma], line[line.index(after: comma)...].dropLast())
            } else {
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count >= 4 else { continue }
                (what, state) = (fields[1], fields[3])
            }
            let v4 = what.hasPrefix("tcp4 "), v6 = what.hasPrefix("tcp6 ")
            guard v4 || v6 else {
                // A process row: its name, a dot, its number. The name itself may hold dots.
                if let dot = what.lastIndex(of: "."), let pid = Int32(what[what.index(after: dot)...]) {
                    owner = (String(what[..<dot]), pid)
                } else {
                    owner = nil
                }
                continue
            }
            sockets += 1
            guard state == "Listen", let owner, let arrow = what.range(of: "<->") else { continue }
            let local = what[what.index(what.startIndex, offsetBy: 5)..<arrow.lowerBound]
            guard let mark = local.lastIndex(of: v4 ? ":" : "."), let port = Int(local[local.index(after: mark)...]), port > 0 else { continue }
            let exposed = !isLoopback(String(local[..<mark]))
            let key = "\(owner.pid):\(port)"
            if var existing = found[key] {
                existing.exposed = existing.exposed || exposed
                found[key] = existing
            } else {
                found[key] = Reading(port: port, pid: owner.pid, process: owner.name, exposed: exposed)
            }
        }
        return (found.values.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }, sockets)
    }

    /// Loopback and link-local-on-loopback addresses answer only to this Mac. Any other address counts as
    /// reachable. That includes one somebody added to the loopback interface by hand: unless a Mac is set otherwise,
    /// macOS takes a packet for any of its addresses from whichever network it came in by, tunnels aside.
    static func isLoopback(_ address: String) -> Bool {
        address.hasPrefix("127.") || address.hasPrefix("::ffff:127.") || address == "::1" || address == "localhost" || address.hasSuffix("%lo0")
    }

    /// What the tool printed, nothing if it ended with an error, and nil if it had to be stopped or is not there.
    static func run(_ tool: String, _ arguments: [String], within seconds: Double = 3) -> String? {
        guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let started = DispatchTime.now()
        do { try process.run() } catch { return nil }
        // It answers in well under a second. If it ever hangs, it must not take the whole sampler with it.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: started + seconds, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        if process.terminationReason == .uncaughtSignal, DispatchTime.now() >= started + seconds { return nil }
        return process.terminationStatus == 0 ? String(data: data, encoding: .utf8) : ""
    }
}

/// What usually answers on a port, for the ones people recognise. A hint, not a finding: any program can listen
/// anywhere.
enum KnownPorts {
    static let names: [Int: String] = [
        22: "SSH · Remote Login", 25: "Mail", 53: "DNS", 80: "Web", 88: "Kerberos", 111: "RPC", 139: "Windows sharing", 443: "Web (TLS)",
        445: "SMB · File Sharing", 548: "AFP · File Sharing", 587: "Mail", 631: "Printing", 2049: "NFS", 3283: "Remote Management",
        3306: "MySQL", 3689: "Music sharing", 5000: "AirPlay", 5432: "PostgreSQL", 5900: "Screen Sharing", 6379: "Redis", 7000: "AirPlay",
        8080: "Web", 8888: "Web", 9000: "Web", 11434: "Ollama", 27017: "MongoDB", 1883: "MQTT", 5353: "Bonjour",
    ]

    static func name(_ port: Int) -> String? { names[port] }
}
