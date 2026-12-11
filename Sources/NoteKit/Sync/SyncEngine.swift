import Foundation

/// Persistent sync state of one account (Application Support/Sync/<id>.json).
public struct SyncState: Codable, Equatable, Sendable {
    public var version = 2
    public var records: [String: SyncRecord] = [:]
    public var conflicts: [String: SyncConflict] = [:]
    public var resolutions: [String: ConflictResolution] = [:]
    public var lastSync: Date?
    /// The NAS folder as this device last saw it (nil: never looked at all of it).
    public var remote: [String: RemoteStamp]?
    public var lastFullScan: Date?
    /// Names this device's journal in the change feed.
    public var deviceID = UUID().uuidString.lowercased()
    /// This device's journal, and whether the NAS copy is behind it.
    public var journal: ChangeJournal?
    public var journalDirty = false
    /// The feed folder exists on the NAS and holds this device's journal.
    public var feedReady = false
    /// How far the other devices' journals have been read (by file name).
    public var feedSeen: [String: FeedCursor] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        // Fields added after version 1 are optional, so an older state file keeps its records.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        records = try c.decodeIfPresent([String: SyncRecord].self, forKey: .records) ?? [:]
        conflicts = try c.decodeIfPresent([String: SyncConflict].self, forKey: .conflicts) ?? [:]
        resolutions = try c.decodeIfPresent([String: ConflictResolution].self, forKey: .resolutions) ?? [:]
        lastSync = try c.decodeIfPresent(Date.self, forKey: .lastSync)
        remote = try c.decodeIfPresent([String: RemoteStamp].self, forKey: .remote)
        lastFullScan = try c.decodeIfPresent(Date.self, forKey: .lastFullScan)
        deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? deviceID
        journal = try c.decodeIfPresent(ChangeJournal.self, forKey: .journal)
        journalDirty = try c.decodeIfPresent(Bool.self, forKey: .journalDirty) ?? false
        feedReady = try c.decodeIfPresent(Bool.self, forKey: .feedReady) ?? false
        feedSeen = try c.decodeIfPresent([String: FeedCursor].self, forKey: .feedSeen) ?? [:]
    }
}

public struct SyncProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case scanning
        case transferring
        case finished
    }

    public var phase: Phase
    public var completed: Int
    public var total: Int
    public var currentItem: String?

    public var fraction: Double { total == 0 ? 0 : Double(completed) / Double(total) }
}

public struct SyncReport: Sendable, Equatable {
    public var uploaded = 0
    public var downloaded = 0
    public var deletedLocal = 0
    public var deletedRemote = 0
    public var conflicts: [SyncConflict] = []
    public var errors: [String] = []
    /// Local paths that changed (for refreshing open views).
    public var changedLocalPaths: [String] = []
    /// The pass listed the whole NAS folder (false: it only followed the change feed).
    public var fullScan = false
    public var finished = Date()

    public var transferred: Int { uploaded + downloaded + deletedLocal + deletedRemote }
}

public enum SyncError: Error, LocalizedError {
    case remoteFolderMissing(String)
    case suspiciousEmptyRemote

    public var errorDescription: String? {
        switch self {
        case .remoteFolderMissing(let p): return "NAS에서 노트 폴더(\(p))를 찾을 수 없습니다."
        case .suspiciousEmptyRemote:
            return "NAS 폴더가 비어 있는 것으로 보여 안전을 위해 동기화를 멈췄습니다. NAS 상태를 확인해 주세요."
        }
    }
}

/// The snapshot a quick pass relied on does not match the NAS; look at all of it.
private struct SnapshotStale: Error {}
/// The change feed is missing, damaged or no longer reaches back far enough.
private struct FeedUnusable: Error {}

/// Two-way mirror between a local folder and a NAS folder.
///
/// The app always works on the local mirror (fast, offline-capable); the
/// engine reconciles it with the NAS using `SyncPlanner`. State is saved after
/// every transfer, so an interrupted sync resumes where it stopped.
///
/// A pass is `full` (lists the whole NAS folder) or `quick` (follows the change
/// feed, see `ChangeJournal`). Either way the planner gets the same three
/// inputs; a quick pass takes the NAS side from the snapshot of the last look,
/// brought up to date with the paths other devices journaled. Before a quick
/// pass overwrites or deletes something on the NAS it checks that the snapshot
/// was right about it, and switches to a full pass when it was not.
public actor SyncEngine {
    public let localRoot: URL
    public let remoteRoot: String
    private let remote: RemoteFileSystem
    private let stateURL: URL
    private let deviceName: String
    private var state: SyncState
    private let fm = FileManager.default
    /// The running pass is quick: check the NAS before overwriting or deleting there.
    private var verifying = false
    /// Folders this pass created on the NAS (nothing in them can be unknown).
    private var freshDirectories: Set<String> = []

    /// Waits between attempts at one action after a dropped connection or a busy answer.
    private let retryDelays: [TimeInterval]
    /// Waits while the NAS's web service is not answering (502/503/504): restarts take longer
    /// than a hiccup. Spent once per outage; see `outageWaited`.
    private let outageDelays: [TimeInterval]
    /// The pass already sat through `outageDelays` without the NAS coming back: the actions
    /// after it are tried once each instead of waiting that long again.
    private var outageWaited = false

    public init(remote: RemoteFileSystem, localRoot: URL, remoteRoot: String, stateURL: URL,
                deviceName: String = "iPad", retryDelays: [TimeInterval] = [1, 2],
                outageDelays: [TimeInterval] = [2, 4, 8, 16]) {
        self.retryDelays = retryDelays
        self.outageDelays = outageDelays
        self.remote = remote
        self.localRoot = localRoot
        self.remoteRoot = RemotePath.normalize(remoteRoot)
        self.stateURL = stateURL
        self.deviceName = deviceName
        if let data = try? Data(contentsOf: stateURL),
           let decoded = try? NotebookDocument.decoder.decode(SyncState.self, from: data) {
            state = decoded
        } else {
            state = SyncState()
        }
        try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
    }

    public var currentState: SyncState { state }
    public var conflicts: [SyncConflict] { state.conflicts.values.sorted { $0.path < $1.path } }
    public var lastSync: Date? { state.lastSync }
    /// When the whole NAS folder was last listed (nil: never).
    public var lastFullScan: Date? { state.lastFullScan }

    private func saveState() {
        try? fm.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? NotebookDocument.encoder.encode(state) { try? data.write(to: stateURL, options: .atomic) }
    }

    /// Where `rel` lives on the NAS. Always spelled precomposed (NFC), whatever spelling the
    /// file system, an older state file or a journal used.
    private func remotePath(_ rel: String) -> String { RemotePath.join(remoteRoot, RemotePath.precomposed(rel)) }
    private func localURL(_ rel: String) -> URL { localRoot.appendingRemotePath(rel) }

    // MARK: Scanning

    func scanLocal() -> [String: LocalEntry] {
        var out: [String: LocalEntry] = [:]
        // (path as synced, folder as spelled on disk): Apple file systems hand names back
        // decomposed; everything that leaves this device is precomposed (NFC).
        var queue: [(rel: String, disk: URL)] = [("/", localRoot)]
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            let names = (try? fm.contentsOfDirectory(atPath: dir.disk.path)) ?? []
            for name in names where !FileNaming.isIgnored(name) {
                let rel = RemotePath.join(dir.rel, RemotePath.precomposed(name))
                let disk = dir.disk.appendingPathComponent(name)
                guard let attrs = try? fm.attributesOfItem(atPath: disk.path) else { continue }
                let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
                out[rel] = LocalEntry(path: rel, isDirectory: isDir, size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                                      modified: attrs[.modificationDate] as? Date)
                if isDir { queue.append((rel, disk)) }
            }
        }
        return out
    }

    func scanRemote() async throws -> [String: RemoteItem] {
        if try await remote.stat(remoteRoot) == nil {
            if state.records.isEmpty {
                try await remote.createDirectory(remoteRoot)
            } else {
                throw SyncError.remoteFolderMissing(remoteRoot)
            }
        }
        var listing = try await remote.listRecursive(remoteRoot)
        if listing.contains(where: { !RemotePath.isPrecomposed($0.name) && !FileNaming.isIgnored($0.name) }) {
            // Names an earlier version uploaded decomposed: fold them into the precomposed ones.
            // Best effort: what could not be merged now is tried again at the next full pass.
            do {
                try await mergeDecomposedNames(in: remoteRoot)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as RemoteError where error.stopsSync {
                throw error
            } catch {}
            listing = try await remote.listRecursive(remoteRoot)
        }
        var out: [String: RemoteItem] = [:]
        for item in listing {
            guard let rel = RemotePath.relative(item.path, to: remoteRoot), rel != "/" else { continue }
            if RemotePath.components(rel).contains(where: FileNaming.isIgnored) { continue }
            // Of two spellings of one name (a merge that could not finish), the precomposed one counts.
            if out[rel] != nil, !RemotePath.isPrecomposed(item.path) { continue }
            var copy = item
            copy.path = RemotePath.precomposed(rel)
            out[copy.path] = copy
        }
        return out
    }

    // MARK: Decomposed names

    /// Versions up to 0.1.22 uploaded names the way the iPad's file system spells them
    /// (decomposed, NFD). A Linux NAS keeps "내신" (NFD) and "내신" (NFC, from Android or a PC)
    /// as two folders that look the same. This renames decomposed names in `dir` (spelled as on
    /// the NAS) and below; where both spellings exist, the decomposed one is folded into the other.
    private func mergeDecomposedNames(in dir: String) async throws {
        let children = try await remote.list(dir).filter { !FileNaming.isIgnored($0.name) }
        for child in children where !RemotePath.isPrecomposed(child.name) {
            try Task.checkCancellation()
            let name = RemotePath.precomposed(child.name)
            if let twin = children.first(where: { RemotePath.sameSpelling($0.name, name) }) {
                try await fold(child, into: twin)
            } else {
                let target = RemotePath.join(dir, name)
                // No twin listed, yet the precomposed name answers: this storage does not tell
                // the spellings apart (the Files app, some SMB servers). Nothing to merge.
                if try await remote.stat(target) != nil { continue }
                try await remote.move(child.path, to: target)
            }
        }
        for child in try await remote.list(dir) where child.isDirectory && !FileNaming.isIgnored(child.name) {
            try await mergeDecomposedNames(in: child.path)
        }
    }

    /// Moves what `source` (decomposed spelling) holds into `target`, then removes `source`.
    /// Of a file that exists under both spellings, the newer one stays.
    private func fold(_ source: RemoteItem, into target: RemoteItem) async throws {
        guard source.isDirectory == target.isDirectory else { return }   // a file and a folder: leave both
        if !source.isDirectory {
            if (source.modified ?? .distantPast) > (target.modified ?? .distantPast) {
                try await remote.delete(target.path)
                try await remote.move(source.path, to: target.path)
            } else {
                try await remote.delete(source.path)
            }
            return
        }
        let existing = try await remote.list(target.path)
        var unmoved = false
        for child in try await remote.list(source.path) {
            try Task.checkCancellation()
            // Any spelling of the same name counts; the precomposed one first.
            let twins = existing.filter { $0.name == child.name }
            if let twin = twins.first(where: { RemotePath.isPrecomposed($0.name) }) ?? twins.first {
                if twin.isDirectory != child.isDirectory { unmoved = true; continue }
                try await fold(child, into: twin)
            } else {
                try await remote.move(child.path, to: RemotePath.join(target.path, RemotePath.precomposed(child.name)))
            }
        }
        if !unmoved { try await remote.delete(source.path) }
    }

    // MARK: Change feed

    private var feedFolder: String { remotePath("/" + ChangeJournal.folderName) }

    private var tmpDirectory: URL { localRoot.appendingPathComponent(".sync-tmp", isDirectory: true) }

    /// Reads the other devices' journals. Returns the paths they changed since the
    /// last read and the cursors to remember once those paths have been looked at.
    /// `strict`: fail when a journal cannot tell everything that happened (quick pass).
    private func readFeed(strict: Bool) async throws -> (paths: Set<String>, cursors: [String: FeedCursor]) {
        let listing: [RemoteItem]
        do {
            listing = try await remote.list(feedFolder)
        } catch RemoteError.notFound {
            // No feed yet. A missing sync folder is for the full pass to report.
            if strict, try await remote.stat(remoteRoot) == nil { throw FeedUnusable() }
            listing = []
        }
        var paths: Set<String> = []
        var cursors: [String: FeedCursor] = [:]
        let own = state.deviceID + ".json"
        for item in listing where !item.isDirectory && item.name.hasSuffix(".json") && item.name != own {
            let seen = state.feedSeen[item.name]
            if let seen, seen.sig == item.signature { continue }
            try fm.createDirectory(at: tmpDirectory, withIntermediateDirectories: true)
            let tmp = tmpDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: tmp) }
            let journal: ChangeJournal
            do {
                try await remote.download(item.path, to: tmp)
                journal = try JSONDecoder().decode(ChangeJournal.self, from: Data(contentsOf: tmp))
            } catch {
                if strict { throw FeedUnusable() }
                continue   // half-written or foreign file; read it next time
            }
            if let changed = journal.changes(after: seen?.seq ?? 0) {
                paths.formUnion(changed.map { RemotePath.normalize($0) })
            } else if strict {
                throw FeedUnusable()
            }
            cursors[item.name] = FeedCursor(sig: item.signature, seq: journal.seq)
        }
        return (paths, cursors)
    }

    private static func drop(_ path: String, from snapshot: inout [String: RemoteStamp]) {
        for key in snapshot.keys where RemotePath.isAncestor(path, of: key) { snapshot[key] = nil }
    }

    private static func put(_ item: RemoteItem, at path: String, in snapshot: inout [String: RemoteStamp]) {
        if let old = snapshot[path], old.d != item.isDirectory { drop(path, from: &snapshot) }
        snapshot[path] = RemoteStamp(item)
        // It exists, so the folders above it do too.
        var parent = RemotePath.parent(path)
        while parent != "/" && snapshot[parent]?.d != true {
            snapshot[parent] = RemoteStamp(RemoteItem(path: parent, isDirectory: true))
            parent = RemotePath.parent(parent)
        }
    }

    /// Looks at `paths` on the NAS and brings the snapshot up to date with what is there.
    private func refresh(_ paths: Set<String>, in snapshot: inout [String: RemoteStamp]) async throws {
        let wanted = paths.filter { $0 != "/" && !RemotePath.components($0).contains(where: FileNaming.isIgnored) }
        let groups = Dictionary(grouping: wanted) { RemotePath.parent($0) }
        for (parent, children) in groups {
            try Task.checkCancellation()
            if children.count > 2 {
                // Many changes in one folder (a notebook's pages): one listing instead of many lookups.
                var listed: [String: RemoteItem] = [:]
                do {
                    for item in try await remote.list(remotePath(parent)) {
                        if let rel = RemotePath.relative(item.path, to: remoteRoot) { listed[rel] = item }
                    }
                } catch RemoteError.notFound {
                    if parent != "/" { Self.drop(parent, from: &snapshot) }
                    continue
                }
                for child in children {
                    if let item = listed[child] {
                        Self.put(item, at: child, in: &snapshot)
                    } else {
                        Self.drop(child, from: &snapshot)
                    }
                }
            } else {
                for child in children {
                    if let item = try await remote.stat(remotePath(child)) {
                        Self.put(item, at: child, in: &snapshot)
                    } else {
                        Self.drop(child, from: &snapshot)
                    }
                }
            }
        }
    }

    /// The NAS side for a quick pass: the snapshot, updated from the change feed.
    private func scanRemoteQuickly() async throws -> [String: RemoteItem] {
        guard var snapshot = state.remote else { throw FeedUnusable() }
        let feed = try await readFeed(strict: true)
        if !feed.paths.isEmpty {
            do {
                try await refresh(feed.paths, in: &snapshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as RemoteError where error.stopsSync {
                throw error
            } catch {
                throw FeedUnusable()
            }
        }
        if !feed.cursors.isEmpty {
            state.remote = snapshot
            state.feedSeen.merge(feed.cursors) { _, new in new }
            saveState()
        }
        var out: [String: RemoteItem] = [:]
        out.reserveCapacity(snapshot.count)
        for (path, stamp) in snapshot { out[path] = stamp.item(path: path) }
        return out
    }

    /// Notes a change this device made on the NAS: in the snapshot (`item` nil = gone)
    /// and in the journal other devices read.
    private func remoteDidChange(_ path: String, _ item: RemoteItem?) {
        if state.remote != nil {
            if let item {
                state.remote?[path] = RemoteStamp(item)
            } else {
                for key in (state.remote ?? [:]).keys where RemotePath.isAncestor(path, of: key) {
                    state.remote?[key] = nil
                }
            }
        }
        var journal = state.journal ?? ChangeJournal(device: state.deviceID, name: deviceName)
        journal.record(path)
        state.journal = journal
        state.journalDirty = true
    }

    /// Uploads this device's journal when it has news (best effort: a read-only
    /// NAS simply has no feed, and other devices fall back to full passes).
    private func publishJournal() async {
        guard state.journalDirty || !state.feedReady else { return }
        let journal = state.journal ?? ChangeJournal(device: state.deviceID, name: deviceName)
        let tmp = tmpDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.createDirectory(at: tmpDirectory, withIntermediateDirectories: true)
            // Servers without ETags tell versions apart by size and whole-second time, so
            // two versions written within a second must differ in size.
            var padded = journal
            padded.pad = String(repeating: " ", count: journal.seq % 61)
            try JSONEncoder().encode(padded).write(to: tmp)
            if !state.feedReady { try await remote.createDirectory(feedFolder) }
            _ = try await remote.upload(from: tmp, to: RemotePath.join(feedFolder, journal.fileName), modified: nil)
            // Changes journaled while the upload ran stay dirty.
            if state.journal == nil || state.journal == journal { state.journalDirty = false }
            state.journal = state.journal ?? journal
            state.feedReady = true
        } catch {
            state.feedReady = false
        }
        saveState()
    }

    /// Quick passes only: throws `SnapshotStale` when the NAS does not hold at `path`
    /// what the snapshot says, i.e. something changed there that no journal mentioned.
    private func verifySnapshot(_ path: String, known: RemoteItem?, deleting: Bool) async throws {
        guard verifying else { return }
        guard let known else {
            // Believed new on the NAS. Inside a folder this pass created there is nothing to find.
            if freshDirectories.contains(RemotePath.parent(path)) { return }
            if try await remote.stat(remotePath(path)) != nil { throw SnapshotStale() }
            return
        }
        if known.isDirectory {
            guard deleting else { return }
            var expected: [String: String] = [:]
            for (key, stamp) in state.remote ?? [:] where key != path && RemotePath.isAncestor(path, of: key) {
                expected[key] = stamp.item(path: key).signature
            }
            var actual: [String: String] = [:]
            do {
                for item in try await remote.listRecursive(remotePath(path)) {
                    guard let rel = RemotePath.relative(item.path, to: remoteRoot),
                          !RemotePath.components(rel).contains(where: FileNaming.isIgnored) else { continue }
                    actual[rel] = item.signature
                }
            } catch RemoteError.notFound {
                return   // already gone
            }
            if actual != expected { throw SnapshotStale() }
        } else if let actual = try await remote.stat(remotePath(path)), actual.signature != known.signature {
            throw SnapshotStale()
        }
    }

    // MARK: Running

    /// One sync pass. `busy` holds library paths of notebooks open for editing.
    public func run(options: SyncOptions, busy: Set<String> = [], mode: SyncMode = .full,
                    progress: (@Sendable (SyncProgress) -> Void)? = nil) async throws -> SyncReport {
        do {
            return try await run(options: options, busy: busy, mode: mode, progress: progress, followUp: false)
        } catch is SnapshotStale {
            // The quick pass met something on the NAS it did not know about.
            state.remote = nil
            saveState()
            return try await run(options: options, busy: busy, mode: .full, progress: progress, followUp: false)
        }
    }

    private func run(options: SyncOptions, busy: Set<String>, mode: SyncMode,
                     progress: (@Sendable (SyncProgress) -> Void)?, followUp: Bool) async throws -> SyncReport {
        progress?(SyncProgress(phase: .scanning, completed: 0, total: 0, currentItem: nil))
        if state.journalDirty { await publishJournal() }   // left over from an interrupted pass

        var scanned: [String: RemoteItem]?
        if mode == .quick, state.remote != nil {
            do {
                scanned = try await scanRemoteQuickly()
            } catch is FeedUnusable {
                scanned = nil
            }
        }
        let quick = scanned != nil
        let remoteItems: [String: RemoteItem]
        if let scanned {
            remoteItems = scanned
        } else {
            // Journals are read before the listing, so nothing written in between is missed.
            let feed = try? await readFeed(strict: false)
            try Task.checkCancellation()
            remoteItems = try await scanRemote()
            // Safety: never turn "the NAS answered with nothing" into "delete everything here".
            let knownRemote = state.records.values.filter { $0.remoteSig != nil }.count
            if remoteItems.isEmpty && knownRemote >= 5 { throw SyncError.suspiciousEmptyRemote }
            state.remote = remoteItems.mapValues { RemoteStamp($0) }
            state.lastFullScan = Date()
            if let feed { state.feedSeen.merge(feed.cursors) { _, new in new } }
        }
        verifying = quick
        freshDirectories = []
        outageWaited = false
        defer { verifying = false }
        let localItems = scanLocal()

        // A wiped mirror re-downloads instead of deleting the NAS copy.
        let knownLocal = state.records.values.filter { $0.localSig != nil }.count
        if localItems.isEmpty && knownLocal >= 5 {
            state.records = [:]
        }

        var resolutions = state.resolutions
        if options.keepBothOnConflict {
            for path in state.conflicts.keys where resolutions[path] == nil { resolutions[path] = .keepBoth }
        }

        let plan = SyncPlanner.plan(local: localItems, remote: remoteItems, base: state.records, busy: busy,
                                    resolutions: resolutions, downloadOnDemand: options.downloadOnDemand)
        var report = SyncReport()
        report.fullScan = !quick
        let transfers = plan.actions.filter { $0.phase != 4 }.count
        var done = 0
        var madeCopies = false

        for action in plan.actions {
            try Task.checkCancellation()
            if action.phase != 4 {
                progress?(SyncProgress(phase: .transferring, completed: done, total: transfers,
                                       currentItem: RemotePath.name(action.path)))
            }
            do {
                // Dropped connections and busy-NAS answers are retried a couple of times
                // (every action is idempotent) before they count as a failure.
                // A NAS whose web service is not answering (502/503/504: restarting, updating)
                // gets more time, once: if it is still away after that, the rest of the pass
                // does not wait again and the next pass picks up what is left.
                var attempt = 0, outageAttempt = 0
                while true {
                    do {
                        try await execute(action, remote: remoteItems, report: &report)
                        break
                    } catch let error as RemoteError where error.isGatewayOutage {
                        guard !outageWaited, outageAttempt < outageDelays.count else {
                            outageWaited = true
                            throw error
                        }
                        try await Task.sleep(nanoseconds: UInt64(outageDelays[outageAttempt] * 1_000_000_000))
                        outageAttempt += 1
                    } catch let error as RemoteError where error.isRetryable && attempt < retryDelays.count {
                        try await Task.sleep(nanoseconds: UInt64(retryDelays[attempt] * 1_000_000_000))
                        attempt += 1
                    }
                }
                if case .conflictCopy = action { madeCopies = true }
            } catch let error as RemoteError where error.stopsSync {
                saveState()
                await publishJournal()
                throw error   // credentials / certificate / full-disk problems stop the whole sync
            } catch is CancellationError {
                saveState()
                throw CancellationError()
            } catch let stale as SnapshotStale {
                saveState()
                throw stale
            } catch {
                report.errors.append("\(action.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))): \(error.localizedDescription)")
            }
            if action.phase != 4 {
                done += 1
                if done % 10 == 0 { saveState() }
            }
        }

        // Resolutions that were applied are consumed; new conflicts are remembered.
        for root in resolutions.keys where !busy.contains(where: { RemotePath.isAncestor($0, of: root) }) {
            state.resolutions[root] = nil
            state.conflicts[root] = nil
        }
        var conflicts: [String: SyncConflict] = [:]
        for c in plan.conflicts { conflicts[c.path] = state.conflicts[c.path] ?? c }
        state.conflicts = conflicts
        state.lastSync = Date()
        saveState()
        await publishJournal()

        report.conflicts = conflicts.values.sorted { $0.path < $1.path }
        report.finished = Date()
        progress?(SyncProgress(phase: .finished, completed: transfers, total: transfers, currentItem: nil))

        let autoResolve = options.keepBothOnConflict && !plan.conflicts.isEmpty
        if !followUp && (madeCopies || autoResolve) {
            // Upload conflict copies right away / settle new conflicts as "keep both".
            // The NAS was just looked at, so the follow-up works from the snapshot.
            let next = try await run(options: options, busy: busy, mode: .quick, progress: nil, followUp: true)
            report.uploaded += next.uploaded
            report.downloaded += next.downloaded
            report.changedLocalPaths += next.changedLocalPaths
            report.conflicts = next.conflicts
            report.errors += next.errors
        }
        return report
    }

    private func execute(_ action: SyncAction, remote remoteItems: [String: RemoteItem],
                         report: inout SyncReport) async throws {
        let p = RemotePath.precomposed(action.path)
        switch action {
        case .makeRemoteDirectory:
            if verifying, remoteItems[p] == nil {
                // A folder nobody journaled: its contents are unknown.
                if try await remote.stat(remotePath(p)) != nil { throw SnapshotStale() }
                freshDirectories.insert(p)
            }
            try await remote.createDirectory(remotePath(p))
            state.records[p] = SyncRecord(isDirectory: true, localSig: "dir", remoteSig: "dir")
            remoteDidChange(p, RemoteItem(path: p, isDirectory: true))

        case .makeLocalDirectory:
            try fm.createDirectory(at: localURL(p), withIntermediateDirectories: true)
            state.records[p] = SyncRecord(isDirectory: true, localSig: "dir", remoteSig: "dir")
            report.changedLocalPaths.append(p)

        case .upload:
            let url = localURL(p)
            guard let entry = localEntry(p) else { return }   // vanished meanwhile
            try await verifySnapshot(p, known: remoteItems[p], deleting: false)
            var item = try await remote.upload(from: url, to: remotePath(p), modified: entry.modified)
            if item == nil { item = try await remote.stat(remotePath(p)) }
            var seen = item ?? RemoteItem(path: p, isDirectory: false, size: entry.size, modified: entry.modified)
            seen.path = p
            remoteDidChange(p, seen)
            state.records[p] = SyncRecord(isDirectory: false, localSig: entry.signature, remoteSig: item?.signature,
                                          remoteSize: item?.size ?? entry.size, remoteModified: item?.modified)
            report.uploaded += 1

        case .download:
            guard let item = remoteItems[p] else { return }
            try await downloadFile(p, item: item)
            report.downloaded += 1
            report.changedLocalPaths.append(p)

        case .deleteRemote:
            try await verifySnapshot(p, known: remoteItems[p], deleting: true)
            try await remote.delete(remotePath(p))
            removeRecords(under: p)
            remoteDidChange(p, nil)
            report.deletedRemote += 1

        case .deleteLocal:
            let url = localURL(p)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            removeRecords(under: p)
            report.deletedLocal += 1
            report.changedLocalPaths.append(p)

        case .placeholder:
            guard let item = remoteItems[p] else { return }
            state.records[p] = SyncRecord(isDirectory: false, localSig: nil, remoteSig: item.signature,
                                          remoteSize: item.size, remoteModified: item.modified)

        case .adopt:
            guard let item = remoteItems[p], let entry = localEntry(p) else { return }
            state.records[p] = SyncRecord(isDirectory: item.isDirectory, localSig: entry.signature,
                                          remoteSig: item.signature, remoteSize: item.size,
                                          remoteModified: item.modified)

        case .forget:
            state.records[p] = nil

        case .conflictCopy:
            try makeConflictCopy(p)
            report.changedLocalPaths.append(RemotePath.parent(p))
        }
    }

    private func localEntry(_ rel: String) -> LocalEntry? {
        guard let attrs = try? fm.attributesOfItem(atPath: localURL(rel).path) else { return nil }
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        return LocalEntry(path: rel, isDirectory: isDir, size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                          modified: attrs[.modificationDate] as? Date)
    }

    private func removeRecords(under prefix: String) {
        for key in state.records.keys where RemotePath.isAncestor(prefix, of: key) {
            state.records[key] = nil
        }
    }

    private func downloadFile(_ rel: String, item: RemoteItem) async throws {
        let tmpDir = tmpDirectory
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let tmp = tmpDir.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        try await remote.download(remotePath(rel), to: tmp)
        let dest = localURL(rel)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: tmp, to: dest)
        if let modified = item.modified {
            try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: dest.path)
        }
        let entry = localEntry(rel)
        state.records[rel] = SyncRecord(isDirectory: false, localSig: entry?.signature, remoteSig: item.signature,
                                        remoteSize: item.size, remoteModified: item.modified)
    }

    private func makeConflictCopy(_ rel: String) throws {
        let source = localURL(rel)
        guard fm.fileExists(atPath: source.path) else { return }
        let parent = RemotePath.parent(rel)
        let copyName = FileNaming.conflictCopyName(for: RemotePath.name(rel), device: deviceName)
        let library = LibraryFileSystem(root: localRoot)
        if NotebookPackage.isPackage(source) {
            let title = FileNaming.split(copyName).base
            try NotebookPackage(url: source).duplicate(into: localURL(parent), title: title)
        } else {
            let (base, ext) = FileNaming.split(copyName)
            let name = FileNaming.unique(base: base, ext: ext) { library.exists(RemotePath.join(parent, $0)) }
            try fm.copyItem(at: source, to: localURL(RemotePath.join(parent, name)))
        }
    }

    // MARK: On-demand files and conflicts

    /// Online-only files directly inside `folder`.
    public func placeholders(in folder: String) -> [LibraryEntry] {
        let dir = RemotePath.normalize(folder)
        return state.records.compactMap { path, record in
            guard record.isPlaceholder, RemotePath.parent(path) == dir,
                  !fm.fileExists(atPath: localURL(path).path) else { return nil }
            return LibraryEntry(path: path, kind: LibraryItemKind.classify(name: RemotePath.name(path), isDirectory: false),
                               modified: record.remoteModified, size: record.remoteSize, isPlaceholder: true)
        }
    }

    /// Online-only files whose name contains `query`.
    public func searchPlaceholders(_ query: String) -> [LibraryEntry] {
        state.records.compactMap { path, record in
            guard record.isPlaceholder, RemotePath.name(path).localizedCaseInsensitiveContains(query) else { return nil }
            return LibraryEntry(path: path, kind: LibraryItemKind.classify(name: RemotePath.name(path), isDirectory: false),
                               modified: record.remoteModified, size: record.remoteSize, isPlaceholder: true)
        }
    }

    /// Downloads an online-only file so it can be opened.
    @discardableResult
    public func materialize(_ path: String) async throws -> URL {
        let rel = RemotePath.normalize(path)
        if let record = state.records[rel], !record.isPlaceholder, fm.fileExists(atPath: localURL(rel).path) {
            return localURL(rel)
        }
        guard let item = try await remote.stat(remotePath(rel)) else { throw RemoteError.notFound(rel) }
        var relItem = item
        relItem.path = rel
        try await downloadFile(rel, item: relItem)
        if state.remote != nil { state.remote?[rel] = RemoteStamp(relItem) }
        saveState()
        return localURL(rel)
    }

    /// Deletes an online-only file on the NAS.
    public func deletePlaceholder(_ path: String) async throws {
        let rel = RemotePath.normalize(path)
        try await remote.delete(remotePath(rel))
        state.records[rel] = nil
        remoteDidChange(rel, nil)
        saveState()
        await publishJournal()
    }

    /// Frees space: removes the local copy of a downloaded file but keeps it on the NAS.
    public func evict(_ path: String) throws {
        let rel = RemotePath.normalize(path)
        guard var record = state.records[rel], !record.isDirectory, FileNaming.packageRoot(of: rel) == nil else { return }
        if let entry = localEntry(rel), entry.signature != record.localSig { return }  // unsynced edits
        try? fm.removeItem(at: localURL(rel))
        record.localSig = nil
        state.records[rel] = record
        saveState()
    }

    /// Chooses how a conflict is settled; applied by the next `run`.
    public func resolve(_ path: String, with resolution: ConflictResolution) {
        state.resolutions[RemotePath.normalize(path)] = resolution
        saveState()
    }

    /// Forgets everything (e.g. when the sync folder changes).
    public func reset() {
        // The journal keeps its numbering: other devices remember how far they read it.
        var fresh = SyncState()
        fresh.deviceID = state.deviceID
        fresh.journal = state.journal
        fresh.journalDirty = state.journalDirty
        state = fresh
        saveState()
    }
}
