import CryptoKit
import Foundation

// The timeline is kept in one whole file. Writing all of it every five minutes came to 635 MB a day for a full week, so
// while the app runs a save adds one line to a journal beside it, and the whole file is written once a day and when
// the app quits. After a quit there is no journal: it only matters when the app was stopped short.
//
// Every whole file carries a stamp of its own, and every line of a journal names the stamp of the file it continues. A
// line is only ever read onto that very file. An older version of the app writes a whole file with no stamp, so a
// journal left beside it is passed over, never mixed in.
//
// Every line also stands by itself: it says what things are now, not how they changed, and carries a checksum. One that
// was damaged or cut short is left out without guessing, and the ones after it still count.
//
// A whole file is put in place first and the journal of the one before it removed after, and whoever reads takes the
// journal first and the whole file after. So wherever a write is cut off, and whenever a reader comes, a journal that
// does not fit is one whose lines the new whole file already holds.

/// Something that may be from a later version, such as an event of a kind this one has not heard of: nil then, and the
/// rest is still read.
struct Lenient<Value: Codable>: Codable {
    var value: Value?

    init(_ value: Value) { self.value = value }
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    func encode(to encoder: Encoder) throws { try value?.encode(to: encoder) }
}

/// One line of the journal: what is new since the save before, and whatever has changed, as it is now.
struct TimelineChange: Codable {
    /// The stamp of the whole file this continues.
    var base: String
    /// 1 for the first line, then one more each time.
    var n: Int
    var minutes: [TimelineMinute]?
    /// Events that are new or have changed, and the ones that went.
    var events: [Lenient<TimelineEvent>]?
    var gone: [UUID]?
    /// The last day of the ledger as it stands, and any that came after it.
    var days: [EnergyDay]?
    var speedTests: [SpeedResult]?
    var crashReports: [String: Date]?

    func apply(to minutes: inout [TimelineMinute], events: inout [TimelineEvent]) {
        minutes += self.minutes ?? []
        if let gone { events.removeAll { gone.contains($0.id) } }
        for event in (self.events ?? []).compactMap(\.value) {
            if let index = events.lastIndex(where: { $0.id == event.id }) { events[index] = event } else { TimelineStore.place(event, in: &events) }
        }
    }
}

enum TimelineJournal {
    static func url(for base: URL) -> URL { base.appendingPathExtension("journal") }

    /// What a line opens with: sixteen digits of a checksum, and a space.
    private static func checksum(_ json: Data) -> Data {
        Data((SHA256.hash(data: json).prefix(8).map { String(format: "%02x", $0) }.joined() + " ").utf8)
    }

    static func line(_ change: TimelineChange) throws -> Data {
        let json = try JSONEncoder().encode(change)
        return checksum(json) + json + [0x0A]
    }

    /// Hands over the changes that belong to the file with this stamp, in order. Returns the number of the last, or
    /// nil if any line had to be left out or is missing: then nothing is to be written after them.
    static func replay(_ data: Data, onto stamp: String?, _ take: (TimelineChange) -> Void) -> Int? {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        // Nothing follows the end of the last line, unless it was cut.
        var last = 0, clean = lines.last?.isEmpty == true
        if clean { lines.removeLast() }
        let decoder = JSONDecoder()
        for line in lines {
            let json = Data(line.dropFirst(17))
            guard line.prefix(17) == checksum(json), let change = try? decoder.decode(TimelineChange.self, from: json),
                  change.base == stamp, change.n > last else {
                clean = false
                continue
            }
            if change.n != last + 1 { clean = false }
            take(change)
            last = change.n
        }
        return clean ? last : nil
    }
}

extension TimelineStore.File {
    mutating func take(_ change: TimelineChange) {
        change.apply(to: &minutes, events: &events)
        var days = days ?? []
        for day in change.days ?? [] {
            if days.last?.day == day.day { days[days.count - 1] = day } else { days.append(day) }
        }
        self.days = days
        speedTests = change.speedTests ?? speedTests
        crashReports = change.crashReports ?? crashReports
    }
}

/// Writes the timeline's two files, off the main thread and one save at a time.
///
/// A line is only added to a journal this copy of the app has read to its end or begun itself, beside the very file
/// it read or wrote. Anything else on the disk (another copy at work on the same file, an older version, a line left
/// out, a write that failed) and the whole file is written instead, as every save used to be.
final class TimelineDisk: @unchecked Sendable {
    /// Which file a path leads to, so that one put in its place is noticed.
    struct Identity: Equatable {
        var number: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int

        init(_ info: stat) {
            number = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }

        init?(at url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            self.init(info)
        }
    }

    /// What is on the disk, as far as this copy of the app knows, and what the next line continues from.
    struct Position {
        var base: Identity
        /// Nil before the first line: there is no journal then.
        var journal: Identity?
        var lines = 0
        /// The timeline as the two files hold it, but for the minutes, of which there are too many to keep twice.
        var kept: TimelineStore.File
        /// How many minutes the store had ever added when this was written.
        var added = 0
    }

    /// A whole file older than this is written anew, and one whose journal has grown past the limit: a day of lines
    /// is about 300 KB.
    static let wholeEvery: TimeInterval = 86_400
    static let journalLimit = 1_000_000

    private let url: URL
    private let queue = DispatchQueue(label: App.bundleID + ".timeline", qos: .utility)
    /// Nil when only a whole file will do.
    private var position: Position?
    /// Files that were there but could not be read. They are moved aside before anything is written in their place.
    private var unreadable: [URL]
    private var behind = false

    init(url: URL, position: Position?, unreadable: [URL]) {
        self.url = url
        self.position = position
        self.unreadable = unreadable
    }

    /// `added` counts every minute the store has ever added. `afresh` leaves nothing of what was there before.
    func save(_ file: TimelineStore.File, added: Int, afresh: Bool = false) {
        queue.async { self.write(file, added: added, afresh: afresh) }
    }

    /// For the moment before the app exits: waits for a save that is under way, and leaves everything in the whole
    /// file, where any version of the app finds it.
    func saveNow(_ file: TimelineStore.File, added: Int, dirty: Bool) {
        queue.sync { if dirty || behind || position?.journal != nil { write(file, added: added, leaving: true) } }
    }

    func wait() { queue.sync {} }

    private func write(_ file: TimelineStore.File, added: Int, afresh: Bool = false, leaving: Bool = false) {
        if afresh { position = nil }
        // The line comes first even when the whole file is due: it is safe at once, and may fit on a disk that has no
        // room for the rest.
        let line = append(file, added: added)
        let due = position.map { position in
            let age = Date().timeIntervalSince1970 - Double(position.base.seconds)
            return leaving || !(0...Self.wholeEvery).contains(age) || (position.journal?.size ?? 0) > Int64(Self.journalLimit)
        } ?? true
        behind = !((due && writeWhole(file, added: added)) || line)
    }

    // MARK: A line

    private func append(_ file: TimelineStore.File, added: Int) -> Bool {
        guard var next = position, let stamp = next.kept.stamp else { return false }
        // Whatever goes wrong from here on, the journal is not to be added to again.
        position = nil
        let fresh = added - next.added
        guard fresh >= 0, fresh <= file.minutes.count, Identity(at: url) == next.base else { return false }

        let kept = next.kept, before = Dictionary(kept.events.map { ($0.id, $0) }, uniquingKeysWith: { $1 }), now = Set(file.events.map(\.id))
        var change = TimelineChange(base: stamp, n: next.lines + 1)
        if fresh > 0 { change.minutes = Array(file.minutes.suffix(fresh)) }
        let events = file.events.filter { before[$0.id] != $0 }, gone = kept.events.map(\.id).filter { !now.contains($0) }
        if !events.isEmpty { change.events = events.map(Lenient.init) }
        if !gone.isEmpty { change.gone = gone }
        if file.days != kept.days { change.days = Array((file.days ?? []).dropFirst(max((kept.days?.count ?? 0) - 1, 0))) }
        if file.speedTests != kept.speedTests { change.speedTests = file.speedTests }
        if file.crashReports != kept.crashReports { change.crashReports = file.crashReports }

        // Taken in as a reader will, the line has to give what the store holds.
        next.kept.take(change)
        next.kept.minutes = file.minutes
        var wanted = file
        wanted.stamp = stamp
        guard next.kept == wanted, let line = try? TimelineJournal.line(change) else { return false }

        // The first line makes the journal, and one that is already there is somebody else's.
        let journal = open(TimelineJournal.url(for: url).path, O_WRONLY | O_APPEND | (next.journal == nil ? O_CREAT | O_EXCL : 0), 0o644)
        guard journal >= 0 else { return false }
        defer { close(journal) }
        var info = stat()
        guard fstat(journal, &info) == 0, next.journal == nil || Identity(info) == next.journal,
              line.withUnsafeBytes({ Darwin.write(journal, $0.baseAddress, $0.count) }) == line.count else { return false }
        // Handed to the drive now rather than when macOS gets round to it, which costs a fortieth of a millisecond.
        // What the drive still has in its own cache a power cut can take, but a line that did not arrive whole is seen
        // when it is read: so there is no waiting for the cache to be emptied.
        guard fsync(journal) == 0, fstat(journal, &info) == 0 else { return false }
        next.journal = Identity(info)
        next.lines += 1
        next.added = added
        next.kept.minutes = []
        position = next
        return true
    }

    // MARK: The whole file

    private func writeWhole(_ file: TimelineStore.File, added: Int) -> Bool {
        var file = file
        file.stamp = UUID().uuidString
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        removeLeftovers()
        guard let data = try? JSONEncoder().encode(file) else { return false }

        // Written beside the old one and then put in its place. The name is this process's own, so two copies never
        // write into one file, and the lock says that somebody is still at it.
        let new = url.appendingPathExtension("new-\(getpid())")
        let handle = open(new.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard handle >= 0 else { return false }
        defer { close(handle) }
        defer { unlink(new.path) }
        flock(handle, LOCK_EX | LOCK_NB)
        guard (try? FileHandle(fileDescriptor: handle, closeOnDealloc: false).write(contentsOf: data)) != nil else { return false }
        // It keeps the permissions of the file it follows, unless those are why that one could not be read.
        var info = stat()
        if !unreadable.contains(url), stat(url.path, &info) == 0 { fchmod(handle, info.st_mode & 0o777) }
        // The contents have to reach the drive before the new name does, or a power cut could leave the name on an
        // empty file with the old one and its journal gone. fsync alone does not order what the drive holds in its
        // own cache; the barrier does, without waiting for the cache to be emptied.
        guard fcntl(handle, F_BARRIERFSYNC) == 0 || fsync(handle) == 0, fstat(handle, &info) == 0,
              setAsideUnreadable(), rename(new.path, url.path) == 0 else { return false }
        // And the new name before the old journal goes.
        if fcntl(handle, F_BARRIERFSYNC) != 0 { fsync(handle) }
        unlink(TimelineJournal.url(for: url).path)
        file.minutes = []
        position = Position(base: Identity(info), kept: file, added: added)
        return true
    }

    /// Whole files that were never finished, because the app was killed while it wrote one. One that is locked is
    /// being written by another copy of the app, and one under a minute old may be about to be locked.
    private func removeLeftovers() {
        let folder = url.deletingLastPathComponent().path, prefix = url.lastPathComponent + ".new-"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix(prefix) && Int32(name.dropFirst(prefix.count)) != nil {
            let path = folder + "/" + name, handle = open(path, O_RDONLY | O_NOFOLLOW)
            guard handle >= 0 else { continue }
            var info = stat()
            if fstat(handle, &info) == 0, Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 60, flock(handle, LOCK_EX | LOCK_NB) == 0 { unlink(path) }
            close(handle)
        }
    }

    /// A timeline that is there but cannot be read (damaged, or from a later version) may still hold years of the
    /// energy ledger. It is never written over: it gets another name, and so does its journal, first, so that the two
    /// are not parted. If that cannot be done nothing is written at all.
    private func setAsideUnreadable() -> Bool {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let aside = url.appendingPathExtension("unreadable-" + stamp.string(from: Date()))
        for file in unreadable where FileManager.default.fileExists(atPath: file.path) {
            // Refuses when the name is taken.
            guard (try? FileManager.default.moveItem(at: file, to: file == url ? aside : TimelineJournal.url(for: aside))) != nil else { return false }
        }
        unreadable = []
        return true
    }
}

extension TimelineStore {
    /// The two files as they were found, and where they are kept.
    struct Saved {
        var url: URL?
        var file: File?
        /// Where the next line goes. Nil when the next save has to be a whole file.
        var position: TimelineDisk.Position?
        /// Files that are there and could not be read.
        var unreadable: [URL] = []

        init() {}

        /// The journal first, then the whole file: see the top of this file.
        init(reading url: URL) {
            self.url = url
            let journalURL = TimelineJournal.url(for: url)
            let journalFile = TimelineDisk.Identity(at: journalURL), journal = try? Data(contentsOf: journalURL)
            guard let base = TimelineDisk.Identity(at: url) else {
                // Not there is a fresh start. Anything else is a file that may yet be readable another day.
                if errno != ENOENT { unreadable = [journalURL, url] }
                return
            }
            guard let data = try? Data(contentsOf: url), var file = try? JSONDecoder().decode(File.self, from: data) else {
                unreadable = [journalURL, url]
                return
            }
            if let journal {
                if let lines = TimelineJournal.replay(journal, onto: file.stamp, { file.take($0) }), file.stamp != nil {
                    position = TimelineDisk.Position(base: base, journal: journalFile, lines: lines, kept: file)
                }
            } else if journalFile != nil {
                unreadable = [journalURL]
            } else if file.stamp != nil {
                position = TimelineDisk.Position(base: base, kept: file)
            }
            position?.kept.minutes = []
            self.file = file
        }
    }
}
