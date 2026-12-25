import Foundation

// The timeline is kept in two files: the whole of it, rewritten about once a day, and beside it a journal with one
// line for every save since. A full week is 2 MB, and writing all of it every five minutes came to 650 MB a day.
//
// Every whole file carries a stamp of its own, and a journal opens by naming the stamp of the file it continues. A
// journal is only ever read onto that very file. An older version of the app writes a whole file with no stamp, so
// what the journal beside it held is passed over then, never mixed in.
//
// A whole file is put in place first and the journal of the one before it removed after, and whoever reads takes the
// journal first and the whole file after. So wherever a write is cut off, and whenever a reader comes, a journal that
// does not fit is one whose lines the new whole file already holds.

/// What turns one list into another: where to take entries out, from the end backwards, then where to put new ones.
struct ListEdit<Element> {
    struct Entry {
        var at: Int
        var value: Element
    }

    var out: [Int] = []
    var put: [Entry] = []

    /// The list with the edit made, or nil when it was not made for this list.
    func applied(to list: [Element]) -> [Element]? {
        var list = list
        for index in out {
            guard list.indices.contains(index) else { return nil }
            list.remove(at: index)
        }
        for entry in put {
            guard entry.at >= 0, entry.at <= list.count else { return nil }
            list.insert(entry.value, at: entry.at)
        }
        return list
    }
}

extension ListEdit where Element: Equatable {
    /// Nil when nothing differs.
    init?(from old: [Element], to new: [Element]) {
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): out.append(offset)
            case .insert(let offset, let value, _): put.append(Entry(at: offset, value: value))
            }
        }
        if out.isEmpty && put.isEmpty { return nil }
    }
}

/// One line of the journal: everything that changed between two saves.
struct TimelineChange<Event> {
    /// 1 for the first line, then one more each time. A line out of turn was written by another copy of the app.
    var n: Int
    /// How many minutes went from the front, and those that came at the end.
    var drop: Int?
    var minutes: [TimelineMinute]?
    var events: ListEdit<Event>?
    var speedTests: ListEdit<SpeedResult>?
    var days: ListEdit<EnergyDay>?
    var crashReports: [String: Date]?
}

extension TimelineChange {
    /// Takes in the minutes and the events, both or neither. The minutes to drop are only counted, and taken off the
    /// front once at the end: moving a week of them up for every line would cost more than all the rest.
    func apply(to minutes: inout [TimelineMinute], dropped: inout Int, events: inout [Event]) -> Bool {
        let drop = drop ?? 0, new = self.minutes ?? []
        guard drop >= 0, dropped + drop <= minutes.count + new.count,
              let next = self.events.map({ $0.applied(to: events) }) ?? events else { return false }
        minutes += new
        dropped += drop
        events = next
        return true
    }
}

extension ListEdit.Entry: Encodable where Element: Encodable {}
extension ListEdit.Entry: Decodable where Element: Decodable {}
extension ListEdit: Encodable where Element: Encodable {}
extension ListEdit: Decodable where Element: Decodable {}
extension TimelineChange: Encodable where Event: Encodable {}
extension TimelineChange: Decodable where Event: Decodable {}

/// The journal as it was found.
struct TimelineJournal {
    private struct Head: Codable {
        /// The stamp of the whole file this continues.
        var base: String
    }

    static func url(for base: URL) -> URL { base.appendingPathExtension("journal") }

    static func head(_ stamp: String) throws -> Data { try JSONEncoder().encode(Head(base: stamp)) + [0x0A] }

    /// Goes through the changes that belong to the file with this stamp, in order, up to the first line that is cut
    /// short, does not read or does not fit. Returns how many were taken, or nil if anything was left over: then
    /// nothing may be written after it.
    static func replay<Event: Decodable>(_ data: Data, onto stamp: String?, _ take: (TimelineChange<Event>) -> Bool) -> Int? {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        // What follows the last line's end: nothing, unless that line was cut.
        let whole = lines.popLast()?.isEmpty == true
        let decoder = JSONDecoder()
        guard let first = lines.first, let head = try? decoder.decode(Head.self, from: first), head.base == stamp else { return nil }
        var count = 0
        for line in lines.dropFirst() {
            guard let change = try? decoder.decode(TimelineChange<Event>.self, from: line), change.n == count + 1, take(change) else { return nil }
            count += 1
        }
        return whole ? count : nil
    }
}

extension TimelineStore.File {
    /// Takes in what the journal holds.
    mutating func replay(_ data: Data) -> Int? {
        var dropped = 0
        defer { minutes.removeFirst(dropped) }
        return TimelineJournal.replay(data, onto: stamp) { (change: TimelineChange<TimelineEvent>) in
            // The whole line fits, or none of it is used.
            guard let speedTests = change.speedTests.map({ $0.applied(to: self.speedTests) }) ?? speedTests,
                  let days = change.days.map({ $0.applied(to: self.days ?? []) }) ?? (days ?? []),
                  change.apply(to: &minutes, dropped: &dropped, events: &events) else { return false }
            self.speedTests = speedTests
            self.days = days
            crashReports = change.crashReports ?? crashReports
            return true
        }
    }
}

/// Writes the timeline's two files, off the main thread and one save at a time.
///
/// A line is only added to a journal this copy of the app has read to its end or begun itself, beside the very file
/// it read or wrote. Anything else on the disk (another copy at work on the same file, an older version, a line cut
/// short, a write that failed) and the whole file is written instead, as every save used to be.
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
        var stamp: String
        var base: Identity
        /// Nil before the first line: there is no journal then.
        var journal: Identity?
        var lines = 0
        /// The timeline as the two files hold it, but for the minutes, of which there are too many to keep twice.
        var kept: TimelineStore.File
        var minutes: Int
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
    /// The file that was there but could not be read. It is moved aside before anything is written in its place.
    private var unreadable: Bool
    private var behind = false

    init(url: URL, position: Position?, unreadable: Bool) {
        self.url = url
        self.position = position
        self.unreadable = unreadable
    }

    /// `added` counts every minute the store has ever added. `whole` leaves nothing of what was there before.
    func save(_ file: TimelineStore.File, added: Int, whole: Bool = false) {
        queue.async { self.write(file, added: added, whole: whole, leaving: false) }
    }

    /// For the moment before the app exits: waits for a save that is under way, then adds only what is new.
    func saveNow(_ file: TimelineStore.File, added: Int, dirty: Bool) {
        queue.sync { if dirty || behind { write(file, added: added, whole: false, leaving: true) } }
    }

    func wait() { queue.sync {} }

    private func write(_ file: TimelineStore.File, added: Int, whole: Bool, leaving: Bool) {
        if whole { position = nil }
        let due = position.map { position in
            let age = Date().timeIntervalSince1970 - Double(position.base.seconds)
            return (position.journal?.size ?? 0) > Int64(Self.journalLimit) || (!leaving && !(0...Self.wholeEvery).contains(age))
        } ?? true
        // A whole file that is due but does not fit on the disk can wait; a line may still fit.
        behind = !((!due && append(file, added: added)) || writeWhole(file, added: added) || append(file, added: added))
    }

    // MARK: A line

    private func append(_ file: TimelineStore.File, added: Int) -> Bool {
        guard var next = position else { return false }
        // Whatever goes wrong from here on, the journal is not to be added to again.
        position = nil
        let fresh = added - next.added, drop = next.minutes + fresh - file.minutes.count
        guard fresh >= 0, fresh <= file.minutes.count, drop >= 0, file.recordingSince == next.kept.recordingSince,
              Identity(at: url) == next.base else { return false }
        var change = TimelineChange<TimelineEvent>(n: next.lines + 1)
        change.drop = drop > 0 ? drop : nil
        change.minutes = fresh > 0 ? Array(file.minutes.suffix(fresh)) : nil
        change.events = ListEdit(from: next.kept.events, to: file.events)
        change.speedTests = ListEdit(from: next.kept.speedTests, to: file.speedTests)
        change.days = ListEdit(from: next.kept.days ?? [], to: file.days ?? [])
        change.crashReports = file.crashReports == next.kept.crashReports ? nil : file.crashReports
        guard var line = try? JSONEncoder().encode(change) else { return false }
        line.append(0x0A)

        // The first line makes the journal, and one that is already there is somebody else's.
        if next.journal == nil {
            guard let head = try? TimelineJournal.head(next.stamp) else { return false }
            line = head + line
        }
        let journal = open(TimelineJournal.url(for: url).path, O_WRONLY | O_APPEND | (next.journal == nil ? O_CREAT | O_EXCL : 0), 0o644)
        guard journal >= 0 else { return false }
        defer { close(journal) }
        var info = stat()
        guard fstat(journal, &info) == 0, next.journal == nil || Identity(info) == next.journal,
              line.withUnsafeBytes({ Darwin.write(journal, $0.baseAddress, $0.count) }) == line.count else { return false }
        // Handed to the drive now rather than when macOS gets round to it, which costs a fortieth of a millisecond.
        // What the drive still has in its own cache a power cut can take, but only from the end, and a line cut short
        // is seen when it is read: so there is no waiting for the cache to be emptied.
        guard fsync(journal) == 0, fstat(journal, &info) == 0 else { return false }
        next.journal = Identity(info)
        next.lines += 1
        next.keep(file, added: added)
        position = next
        return true
    }

    // MARK: The whole file

    private func writeWhole(_ file: TimelineStore.File, added: Int) -> Bool {
        var file = file
        let stamp = UUID().uuidString
        file.stamp = stamp
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(file) else { return false }

        // Written beside the old one and then put in its place. The name is this process's own, so two copies never
        // write into one file.
        let new = url.appendingPathExtension("new-\(getpid())")
        defer { unlink(new.path) }
        guard (try? data.write(to: new)) != nil else { return false }
        if let mode = (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber { chmod(new.path, mode.uint16Value) }
        let handle = open(new.path, O_RDONLY)
        guard handle >= 0 else { return false }
        defer { close(handle) }
        // The contents have to reach the drive before the new name does, or a power cut could leave the name on an
        // empty file with the old one and its journal gone. fsync alone does not order what the drive holds in its
        // own cache; the barrier does, without waiting for the cache to be emptied.
        guard fcntl(handle, F_BARRIERFSYNC) == 0 || fsync(handle) == 0 else { return false }
        var info = stat()
        guard fstat(handle, &info) == 0, setAsideUnreadable(), rename(new.path, url.path) == 0 else { return false }
        unlink(TimelineJournal.url(for: url).path)
        position = Position(stamp: stamp, base: Identity(info), kept: file, minutes: 0)
        position?.keep(file, added: added)
        return true
    }

    /// A timeline that is there but cannot be read (damaged, or from a later version) may still hold years of the
    /// energy ledger. It is never written over: it gets another name, and so does its journal, first, so that the two
    /// are not parted. If that cannot be done nothing is written at all.
    private func setAsideUnreadable() -> Bool {
        guard unreadable else { return true }
        let manager = FileManager.default
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let aside = url.appendingPathExtension("unreadable-" + stamp.string(from: Date()))
        for (from, to) in [(TimelineJournal.url(for: url), TimelineJournal.url(for: aside)), (url, aside)] where manager.fileExists(atPath: from.path) {
            // Refuses when the name is taken.
            guard (try? manager.moveItem(at: from, to: to)) != nil else { return false }
        }
        unreadable = false
        return true
    }
}

extension TimelineDisk.Position {
    mutating func keep(_ file: TimelineStore.File, added: Int) {
        kept = file
        kept.minutes = []
        minutes = file.minutes.count
        self.added = added
    }
}

extension TimelineStore {
    /// The two files as they were found, and where they are kept.
    struct Saved {
        var url: URL?
        var file: File?
        /// Where the next line goes. Nil when the next save has to be a whole file.
        var position: TimelineDisk.Position?
        var unreadable = false

        init() {}

        /// The journal first, then the whole file: see the top of this file.
        init(reading url: URL) {
            self.url = url
            let journalURL = TimelineJournal.url(for: url)
            let journalFile = TimelineDisk.Identity(at: journalURL), journal = try? Data(contentsOf: journalURL)
            guard let base = TimelineDisk.Identity(at: url) else {
                // Not there is a fresh start. Anything else is a file that may yet be readable another day.
                unreadable = errno != ENOENT
                return
            }
            guard let data = try? Data(contentsOf: url), var file = try? JSONDecoder().decode(File.self, from: data) else {
                unreadable = true
                return
            }
            let lines = journal.map { file.replay($0) } ?? (journalFile == nil ? 0 : nil)
            if let stamp = file.stamp, let lines {
                position = TimelineDisk.Position(stamp: stamp, base: base, journal: journalFile, lines: lines, kept: file, minutes: 0)
                position?.keep(file, added: 0)
            }
            self.file = file
        }
    }
}
