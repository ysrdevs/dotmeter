import Foundation

// The timeline is kept in one whole file. Writing all of it every five minutes came to 636 MB a day for a full week, so
// it is written at the first save after a launch, once an hour from then on, and when the app quits. The saves in
// between write a small file beside it, `timeline.json.recent`, with everything that came since.
//
// Both are written the way the whole file always was: all of it, under another name, and then put in place. So there is
// only ever a finished file to read, the one before or the one after.
//
// Every whole file carries a stamp of its own, and the small one names the stamp of the file it goes with. It is only
// ever read together with that very file. One that is left behind by a newer whole file, or by an older version of the
// app, which writes no stamp, is passed over: that file already holds what was in it, or never knew of it.

/// Writes the timeline's two files, off the main thread and one save at a time.
final class TimelineDisk: @unchecked Sendable {
    /// Which file a path leads to, so that one put in its place is noticed.
    private struct Identity: Equatable {
        var number: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int

        init?(at url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            number = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    /// The whole file as this copy of the app last wrote it, which is what the small one goes with.
    private struct Whole {
        var identity: Identity
        var stamp: String
        /// How many minutes the store had ever added, and how many days its ledger had.
        var added: Int
        var days: Int
        /// Saves since that only wrote the small file.
        var saves = 0
    }

    /// With a save every five minutes, a whole file every hour the app runs. Counted, so that no clock can put it off.
    static let savesBetween = 11

    private let url: URL
    private let queue = DispatchQueue(label: App.bundleID + ".timeline", qos: .utility)
    /// Nil until this copy of the app has written one, and whenever a write did not go as it should.
    private var whole: Whole?
    /// Files that were there but could not be read. They are moved aside before anything is written in their place.
    private var unreadable: [URL]
    private var behind = false

    init(url: URL, unreadable: [URL]) {
        self.url = url
        self.unreadable = unreadable
    }

    static func recent(beside url: URL) -> URL { url.appendingPathExtension("recent") }

    /// `added` counts every minute the store has ever added. `afresh` leaves nothing of what was there before.
    func save(_ file: TimelineStore.File, added: Int, afresh: Bool = false) {
        queue.async {
            if afresh { self.whole = nil }
            self.write(file, added: added)
            if afresh { try? FileManager.default.removeItem(at: Self.recent(beside: self.url)) }
        }
    }

    /// For the moment before the app exits: waits for a save that is under way, and leaves everything in the whole
    /// file, where any version of the app finds it.
    func saveNow(_ file: TimelineStore.File, added: Int, dirty: Bool) {
        queue.sync { if dirty || behind || (whole?.saves ?? 0) > 0 { write(file, added: added, leaving: true) } }
    }

    func wait() { queue.sync {} }

    private func write(_ file: TimelineStore.File, added: Int, leaving: Bool = false) {
        // Another copy of the app, or an older version, may have put its own file there. The last to save wins, as ever.
        if let whole, Identity(at: url) != whole.identity { self.whole = nil }
        let due = leaving || (whole?.saves ?? Self.savesBetween) >= Self.savesBetween
        // Whichever cannot be written, the other is tried: a full disk may still have room for the small one.
        behind = !(due ? writeWhole(file, added: added) || writeRecent(file, added: added)
                       : writeRecent(file, added: added) || writeWhole(file, added: added))
    }

    private func writeWhole(_ file: TimelineStore.File, added: Int) -> Bool {
        var file = file
        let stamp = UUID().uuidString
        file.stamp = stamp
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(file), setAsideUnreadable(), (try? data.write(to: url, options: .atomic)) != nil else { return false }
        whole = Identity(at: url).map { Whole(identity: $0, stamp: stamp, added: added, days: file.days?.count ?? 0) }
        return true
    }

    private func writeRecent(_ file: TimelineStore.File, added: Int) -> Bool {
        guard let whole else { return false }
        let recent = file.since(added: added - whole.added, days: whole.days, stamp: whole.stamp)
        guard let data = try? JSONEncoder().encode(recent), (try? data.write(to: Self.recent(beside: url), options: .atomic)) != nil else { return false }
        self.whole?.saves += 1
        return true
    }

    /// A timeline that is there but cannot be read (damaged, or from a later version) may still hold years of the
    /// energy ledger. It is never written over: it gets another name, and so does the small file beside it, first, so
    /// that the two are not parted. If that cannot be done nothing is written at all.
    private func setAsideUnreadable() -> Bool {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let aside = url.appendingPathExtension("unreadable-" + stamp.string(from: Date()))
        for file in unreadable where FileManager.default.fileExists(atPath: file.path) {
            // Refuses when the name is taken.
            guard (try? FileManager.default.moveItem(at: file, to: file == url ? aside : Self.recent(beside: aside))) != nil else { return false }
        }
        unreadable = []
        return true
    }
}

extension TimelineStore.File {
    /// What the small file holds: the minutes added since the whole one, the last day of the ledger it had and any after
    /// that, and everything else as it is now.
    func since(added: Int, days: Int, stamp: String) -> Self {
        var recent = self
        recent.minutes = Array(minutes.suffix(added))
        recent.days = Array((self.days ?? []).dropFirst(max(days - 1, 0)))
        recent.stamp = stamp
        return recent
    }

    /// The two files taken together, if they belong together.
    func with(_ recent: Self) -> Self {
        guard let stamp, recent.stamp == stamp else { return self }
        var all = recent
        all.minutes = Array((minutes + recent.minutes).suffix(TimelineStore.keepMinutes))
        all.days = Array((days ?? []).dropLast()) + (recent.days ?? [])
        return all
    }
}

extension TimelineStore {
    /// The two files as they were found, and where they are kept.
    struct Saved {
        var url: URL?
        var file: File?
        /// Files that are there and could not be read.
        var unreadable: [URL] = []

        init() {}

        /// The small file first: if a new whole one is written in between, that holds what was in it.
        init(reading url: URL) {
            self.url = url
            func read(_ url: URL) -> File? {
                do {
                    return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
                } catch CocoaError.fileReadNoSuchFile {
                    return nil
                } catch {
                    unreadable.append(url)
                    return nil
                }
            }
            let recentURL = TimelineDisk.recent(beside: url), recent = read(recentURL)
            file = read(url)
            if unreadable.contains(url) { unreadable = [recentURL, url] }
            if let recent { file = file?.with(recent) }
        }
    }
}
