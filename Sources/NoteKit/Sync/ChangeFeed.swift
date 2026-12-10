import Foundation

/// How much of the NAS a sync pass looks at.
public enum SyncMode: Sendable, Equatable {
    /// Lists the whole NAS folder. Also notices changes made outside the app
    /// (File Station, a PC…). Slow on a big library: one request per folder.
    case full
    /// Reads only the change feed other devices leave on the NAS and checks the
    /// paths named there; everything else is taken from the snapshot of the last
    /// look. One small request when nothing changed. Falls back to `full` when
    /// there is no snapshot yet or the feed cannot be trusted.
    case quick
}

/// The change feed: every device keeps one small journal file on the NAS
/// (`<sync folder>/.note-sync/<device id>.json`) naming the paths it changed
/// there. The NAS cannot push, so this is the next best thing: other devices
/// learn what changed from one folder listing instead of walking every folder.
///
/// The format is shared with the Android app (plain JSON, integers and strings only).
public struct ChangeJournal: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// Sequence number of the change.
        public var s: Int
        /// Path relative to the sync folder ("/강의/a.inknote/pages/1.ink").
        public var p: String

        public init(s: Int, p: String) {
            self.s = s
            self.p = p
        }
    }

    public var format = 1
    public var device: String
    public var name: String
    /// Sequence number of the newest change.
    public var seq = 0
    /// Every change numbered `first` or later is still listed (an older entry of
    /// a path may have been replaced by a newer one). A reader that last saw a
    /// number below `first - 1` missed something and must look at everything.
    public var first = 1
    public var entries: [Entry] = []
    /// Filler that makes consecutive versions of the file differ in size (see `publishJournal`).
    public var pad: String?

    public static let folderName = ".note-sync"
    public static let maxEntries = 1000

    public init(device: String, name: String) {
        self.device = device
        self.name = name
    }

    public var fileName: String { device + ".json" }

    public mutating func record(_ path: String) {
        entries.removeAll { $0.p == path }
        seq += 1
        entries.append(Entry(s: seq, p: path))
        if entries.count > Self.maxEntries {
            let dropped = entries.count - Self.maxEntries
            first = entries[dropped - 1].s + 1
            entries.removeFirst(dropped)
        }
    }

    /// Paths changed after `cursor`; nil when the journal no longer reaches back that far.
    public func changes(after cursor: Int) -> [String]? {
        if seq < cursor || first > cursor + 1 { return nil }
        return entries.filter { $0.s > cursor }.map(\.p)
    }
}

/// How far a device has read another device's journal.
public struct FeedCursor: Codable, Equatable, Sendable {
    /// Signature of the journal file when it was read (unchanged → not downloaded again).
    public var sig: String
    public var seq: Int
}

/// What the NAS held at a path the last time this device looked.
public struct RemoteStamp: Codable, Equatable, Sendable {
    public var d: Bool
    public var s: Int64
    /// Modification time, milliseconds since 1970.
    public var m: Int64?
    public var e: String?

    public init(_ item: RemoteItem) {
        d = item.isDirectory
        s = item.size
        m = item.modified.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        e = item.etag
    }

    public func item(path: String) -> RemoteItem {
        RemoteItem(path: path, isDirectory: d, size: s,
                   modified: m.map { Date(timeIntervalSince1970: Double($0) / 1000) }, etag: e)
    }
}
