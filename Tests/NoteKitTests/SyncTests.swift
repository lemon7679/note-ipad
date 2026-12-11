import Foundation
import XCTest
@testable import NoteKit

final class SyncPlannerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private func l(_ p: String, _ size: Int64 = 10, dir: Bool = false, at t: TimeInterval = 0) -> (String, LocalEntry) {
        (p, LocalEntry(path: p, isDirectory: dir, size: size, modified: t0.addingTimeInterval(t)))
    }

    private func r(_ p: String, _ size: Int64 = 10, dir: Bool = false, etag: String? = nil) -> (String, RemoteItem) {
        (p, RemoteItem(path: p, isDirectory: dir, size: size, modified: t0, etag: etag))
    }

    private func synced(_ p: String, _ size: Int64 = 10, dir: Bool = false, etag: String? = nil) -> (String, SyncRecord) {
        let le = LocalEntry(path: p, isDirectory: dir, size: size, modified: t0)
        let re = RemoteItem(path: p, isDirectory: dir, size: size, modified: t0, etag: etag)
        return (p, SyncRecord(isDirectory: dir, localSig: le.signature, remoteSig: re.signature, remoteSize: size))
    }

    private func plan(local: [(String, LocalEntry)] = [], remote: [(String, RemoteItem)] = [],
                      base: [(String, SyncRecord)] = [], busy: Set<String> = [],
                      resolutions: [String: ConflictResolution] = [:], onDemand: Bool = true) -> SyncPlan {
        SyncPlanner.plan(local: Dictionary(uniqueKeysWithValues: local), remote: Dictionary(uniqueKeysWithValues: remote),
                         base: Dictionary(uniqueKeysWithValues: base), busy: busy, resolutions: resolutions,
                         downloadOnDemand: onDemand, now: t0)
    }

    func testFirstSyncUploadsLocalAndCreatesFoldersFirst() {
        let p = plan(local: [l("/강의", dir: true), l("/강의/a.pdf")])
        XCTAssertEqual(p.actions, [.makeRemoteDirectory("/강의"), .upload("/강의/a.pdf")])
        XCTAssertTrue(p.conflicts.isEmpty)
    }

    func testNewRemoteFilesArePlaceholdersButNotebooksDownload() {
        let p = plan(remote: [r("/a.pdf"), r("/n.inknote", dir: true), r("/n.inknote/document.json")])
        XCTAssertEqual(p.actions, [.makeLocalDirectory("/n.inknote"), .download("/n.inknote/document.json"),
                                   .placeholder("/a.pdf")])
        let eager = plan(remote: [r("/a.pdf")], onDemand: false)
        XCTAssertEqual(eager.actions, [.download("/a.pdf")])
    }

    func testOneSidedChanges() {
        // Edited here.
        XCTAssertEqual(plan(local: [l("/a", 11, at: 5)], remote: [r("/a")], base: [synced("/a")]).actions, [.upload("/a")])
        // Edited on the NAS.
        XCTAssertEqual(plan(local: [l("/a")], remote: [r("/a", 12)], base: [synced("/a")]).actions, [.download("/a")])
        // Nothing changed.
        XCTAssertEqual(plan(local: [l("/a")], remote: [r("/a")], base: [synced("/a")]).actions, [])
        // Deleted here → delete on NAS.
        XCTAssertEqual(plan(remote: [r("/a")], base: [synced("/a")]).actions, [.deleteRemote("/a")])
        // Deleted on NAS → delete here.
        XCTAssertEqual(plan(local: [l("/a")], base: [synced("/a")]).actions, [.deleteLocal("/a")])
        // Gone everywhere.
        XCTAssertEqual(plan(base: [synced("/a")]).actions, [.forget("/a")])
    }

    func testDeleteVersusEditKeepsTheEdit() {
        XCTAssertEqual(plan(local: [l("/a", 20, at: 9)], base: [synced("/a")]).actions, [.upload("/a")])
        XCTAssertEqual(plan(remote: [r("/a", 20)], base: [synced("/a")]).actions, [.download("/a")])
    }

    func testETagDrivesRemoteChange() {
        let base = [synced("/a", etag: "v1")]
        XCTAssertEqual(plan(local: [l("/a")], remote: [r("/a", etag: "v1")], base: base).actions, [])
        XCTAssertEqual(plan(local: [l("/a")], remote: [r("/a", etag: "v2")], base: base).actions, [.download("/a")])
    }

    func testConflictInPackageBlocksWholeNotebook() {
        let pkg = "/보고서.inknote"
        let p = plan(
            local: [l(pkg, dir: true), l(pkg + "/document.json", 30, at: 3), l(pkg + "/pages/1.ink", 50, at: 3),
                    l(pkg + "/pages", dir: true)],
            remote: [r(pkg, dir: true), r(pkg + "/document.json", 31), r(pkg + "/pages/1.ink"), r(pkg + "/pages", dir: true)],
            base: [synced(pkg, dir: true), synced(pkg + "/document.json"), synced(pkg + "/pages/1.ink"),
                   synced(pkg + "/pages", dir: true)])
        XCTAssertEqual(p.conflicts.map(\.path), [pkg])
        XCTAssertTrue(p.actions.isEmpty, "\(p.actions)")
    }

    func testPlainFileConflict() {
        let p = plan(local: [l("/a.pdf", 11, at: 2)], remote: [r("/a.pdf", 12)], base: [synced("/a.pdf")])
        XCTAssertEqual(p.conflicts.map(\.path), ["/a.pdf"])
        XCTAssertEqual(p.actions, [])
    }

    func testFirstSyncWithBothSidesAdoptsEqualSizes() {
        XCTAssertEqual(plan(local: [l("/a", 10)], remote: [r("/a", 10)]).actions, [.adopt("/a")])
        XCTAssertEqual(plan(local: [l("/a", 10)], remote: [r("/a", 11)]).conflicts.map(\.path), ["/a"])
    }

    func testDeletedFolderIsOneActionUnlessOtherSideChanged() {
        let base = [synced("/d", dir: true), synced("/d/x"), synced("/d/y")]
        // Deleted here, untouched on NAS.
        XCTAssertEqual(plan(remote: [r("/d", dir: true), r("/d/x"), r("/d/y")], base: base).actions, [.deleteRemote("/d")])
        // Deleted here, but /d/y changed on the NAS: keep the folder and the change.
        let kept = plan(remote: [r("/d", dir: true), r("/d/x"), r("/d/y", 99)], base: base)
        XCTAssertEqual(kept.actions, [.makeLocalDirectory("/d"), .download("/d/y"), .deleteRemote("/d/x")])
        // Deleted on NAS, untouched here.
        XCTAssertEqual(plan(local: [l("/d", dir: true), l("/d/x"), l("/d/y")], base: base).actions, [.deleteLocal("/d")])
    }

    func testBusyNotebooksWait() {
        let p = plan(local: [l("/n.inknote", dir: true), l("/n.inknote/document.json")], busy: ["/n.inknote"])
        XCTAssertEqual(p.actions, [])
    }

    func testPlaceholdersStayOnlineAndFollowRemoteChanges() {
        var rec = synced("/a.pdf")
        rec.1.localSig = nil
        XCTAssertEqual(plan(remote: [r("/a.pdf")], base: [rec]).actions, [])
        XCTAssertEqual(plan(remote: [r("/a.pdf", 50)], base: [rec]).actions, [.placeholder("/a.pdf")])
        XCTAssertEqual(plan(base: [rec]).actions, [.forget("/a.pdf")])
    }

    func testResolutions() {
        let local = [l("/a.pdf", 11, at: 2)], remote = [r("/a.pdf", 12)], base = [synced("/a.pdf")]
        XCTAssertEqual(plan(local: local, remote: remote, base: base, resolutions: ["/a.pdf": .keepLocal]).actions,
                       [.upload("/a.pdf")])
        XCTAssertEqual(plan(local: local, remote: remote, base: base, resolutions: ["/a.pdf": .keepRemote]).actions,
                       [.download("/a.pdf")])
        XCTAssertEqual(plan(local: local, remote: remote, base: base, resolutions: ["/a.pdf": .keepBoth]).actions,
                       [.conflictCopy("/a.pdf"), .download("/a.pdf")])
    }
}

/// End-to-end: two iPads syncing through a "NAS" that is a temp folder.
final class SyncEngineTests: XCTestCase {
    private var dir: TempDir!
    private var nas: LocalFolderFileSystem!
    private let options: SyncOptions = {
        var o = SyncOptions()
        o.downloadOnDemand = true
        return o
    }()

    override func setUpWithError() throws {
        dir = try TempDir()
        nas = LocalFolderFileSystem(rootURL: dir.sub("nas"))
    }

    private func device(_ name: String, remote: RemoteFileSystem? = nil) -> (SyncEngine, LibraryFileSystem) {
        let root = dir.sub("device-\(name)")
        let engine = SyncEngine(remote: remote ?? nas, localRoot: root, remoteRoot: "/home/Notes",
                                stateURL: dir.url.appendingPathComponent("state-\(name).json"), deviceName: name)
        return (engine, LibraryFileSystem(root: root))
    }

    private func bump(_ url: URL, _ text: String) throws {
        try Data(text.utf8).write(to: url)
        // Make sure the signature changes even on coarse file-system clocks.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 10...1000))],
                                              ofItemAtPath: url.path)
    }

    func testNotebookTravelsBetweenDevices() async throws {
        let (engineA, libA) = device("A")
        let (engineB, libB) = device("B")
        let folder = try libA.createFolder(named: "강의", in: "/")
        let doc = NotebookDocument(title: "선형대수", pageCount: 2)
        let package = try NotebookPackage.create(in: libA.url(for: folder), document: doc)
        try package.writeInk(Data(repeating: 1, count: 100), pageID: doc.pages[0].id)

        let first = try await engineA.run(options: options)
        XCTAssertEqual(first.uploaded, 2)   // document.json + one page
        XCTAssertTrue(first.errors.isEmpty, "\(first.errors)")
        let onNAS = try await nas.stat("/home/Notes/강의/선형대수.inknote/document.json")
        XCTAssertNotNil(onNAS)

        let second = try await engineB.run(options: options)
        XCTAssertEqual(second.downloaded, 2)
        let pkgB = NotebookPackage(url: libB.url(for: "/강의/선형대수.inknote"))
        XCTAssertEqual(try pkgB.readDocument().id, doc.id)

        // Edit on B → arrives on A.
        try bump(pkgB.inkURL(pageID: doc.pages[0].id), String(repeating: "x", count: 200))
        let up = try await engineB.run(options: options)
        XCTAssertEqual(up.uploaded, 1)
        let down = try await engineA.run(options: options)
        XCTAssertEqual(down.downloaded, 1)
        XCTAssertEqual(package.readInk(pageID: doc.pages[0].id)?.count, 200)

        // Nothing left to do.
        let idle = try await engineA.run(options: options)
        XCTAssertEqual(idle.transferred, 0)

        // Delete on A → gone on B.
        try libA.delete("/강의/선형대수.inknote")
        _ = try await engineA.run(options: options)
        let deleted = try await engineB.run(options: options)
        XCTAssertEqual(deleted.deletedLocal, 1)
        XCTAssertFalse(libB.exists("/강의/선형대수.inknote"))
    }

    func testConflictIsReportedThenKeptBoth() async throws {
        let (engineA, libA) = device("A")
        let (engineB, libB) = device("B")
        let doc = NotebookDocument(title: "보고서")
        let pkgA = try NotebookPackage.create(in: libA.root, document: doc)
        _ = try await engineA.run(options: options)
        _ = try await engineB.run(options: options)
        let pkgB = NotebookPackage(url: libB.url(for: "/보고서.inknote"))

        try bump(pkgA.inkURL(pageID: doc.pages[0].id), "from A")
        try bump(pkgB.inkURL(pageID: doc.pages[0].id), "from B, longer")
        _ = try await engineA.run(options: options)
        let report = try await engineB.run(options: options)
        XCTAssertEqual(report.conflicts.map(\.path), ["/보고서.inknote"])
        let pending = await engineB.conflicts
        XCTAssertEqual(pending.count, 1)

        await engineB.resolve("/보고서.inknote", with: .keepBoth)
        let resolved = try await engineB.run(options: options)
        XCTAssertTrue(resolved.conflicts.isEmpty)
        XCTAssertEqual(String(decoding: pkgB.readInk(pageID: doc.pages[0].id) ?? Data(), as: UTF8.self), "from A")
        let names = try libB.list("/").map(\.fileName).sorted()
        XCTAssertEqual(names.count, 2, "\(names)")
        let copy = try XCTUnwrap(names.first { $0.contains("충돌 사본") })
        let copyDoc = try NotebookPackage(url: libB.url(for: "/" + copy)).readDocument()
        XCTAssertNotEqual(copyDoc.id, doc.id)
        // The copy was uploaded in the same sync.
        let copyOnNAS = try await nas.stat(RemotePath.join("/home/Notes", copy + "/document.json"))
        XCTAssertNotNil(copyOnNAS)
        let afterConflicts = await engineB.conflicts
        XCTAssertTrue(afterConflicts.isEmpty)
    }

    func testPDFsAreOnDemand() async throws {
        let (engineA, libA) = device("A")
        let (engineB, libB) = device("B")
        try Data(repeating: 7, count: 1000).write(to: libA.url(for: "/강의자료.pdf"))
        _ = try await engineA.run(options: options)
        _ = try await engineB.run(options: options)
        XCTAssertFalse(libB.exists("/강의자료.pdf"))
        let placeholders = await engineB.placeholders(in: "/")
        XCTAssertEqual(placeholders.map(\.fileName), ["강의자료.pdf"])
        XCTAssertTrue(placeholders[0].isPlaceholder)
        XCTAssertEqual(placeholders[0].size, 1000)

        let url = try await engineB.materialize("/강의자료.pdf")
        XCTAssertEqual(try Data(contentsOf: url).count, 1000)
        let afterOpen = await engineB.placeholders(in: "/")
        XCTAssertTrue(afterOpen.isEmpty)
        let idle = try await engineB.run(options: options)
        XCTAssertEqual(idle.transferred, 0)

        try await engineB.evict("/강의자료.pdf")
        XCTAssertFalse(libB.exists("/강의자료.pdf"))
        let back = await engineB.placeholders(in: "/")
        XCTAssertEqual(back.count, 1)
        let stillIdle = try await engineB.run(options: options)
        XCTAssertEqual(stillIdle.deletedRemote, 0)   // evicting is not deleting
    }

    func testEmptyNASIsNotMirroredAsMassDeletion() async throws {
        let (engineA, libA) = device("A")
        for i in 0..<6 { try Data("\(i)".utf8).write(to: libA.url(for: "/f\(i).txt")) }
        _ = try await engineA.run(options: options)
        // Simulate a NAS that suddenly lists nothing (unmounted volume…).
        for i in 0..<6 { try await nas.delete("/home/Notes/f\(i).txt") }
        do {
            _ = try await engineA.run(options: options)
            XCTFail("expected the safety stop")
        } catch SyncError.suspiciousEmptyRemote {
            XCTAssertEqual(try libA.list("/").count, 6)
        }
    }

    func testMissingRemoteFolderAfterSetupIsAnError() async throws {
        let (engineA, libA) = device("A")
        try Data("x".utf8).write(to: libA.url(for: "/a.txt"))
        _ = try await engineA.run(options: options)
        try await nas.delete("/home/Notes")
        do {
            _ = try await engineA.run(options: options)
            XCTFail("expected an error")
        } catch SyncError.remoteFolderMissing {
            XCTAssertTrue(libA.exists("/a.txt"))
        }
    }

    // MARK: Quick passes (change feed)

    func testQuickPassFollowsTheChangeFeed() async throws {
        let counter = CountingFileSystem(nas)
        let (engineA, libA) = device("A", remote: counter)
        let (engineB, libB) = device("B")
        let doc = NotebookDocument(title: "선형대수", pageCount: 5)
        let pkgA = try NotebookPackage.create(in: libA.root, document: doc)
        for page in doc.pages { try pkgA.writeInk(Data(repeating: 1, count: 100), pageID: page.id) }
        // The first pass has nothing to go by and lists the NAS, whatever was asked for.
        let first = try await engineA.run(options: options, mode: .quick)
        XCTAssertTrue(first.fullScan)
        XCTAssertEqual(first.uploaded, 6)
        let firstB = try await engineB.run(options: options, mode: .quick)
        XCTAssertTrue(firstB.fullScan)
        XCTAssertEqual(firstB.downloaded, 6)
        let pkgB = NotebookPackage(url: libB.url(for: "/선형대수.inknote"))

        _ = try await engineA.run(options: options, mode: .quick)   // A meets B's (empty) journal

        // Nothing changed anywhere: one listing of the feed folder, nothing else.
        counter.reset()
        let idle = try await engineA.run(options: options, mode: .quick)
        XCTAssertFalse(idle.fullScan)
        XCTAssertEqual(idle.transferred, 0)
        XCTAssertEqual(counter.lists, 1)
        XCTAssertEqual(counter.recursiveLists, 0)
        XCTAssertEqual(counter.stats, 0)
        XCTAssertEqual(counter.downloads, 0)

        // One page edited on B arrives on A without A walking the NAS folder.
        try bump(pkgB.inkURL(pageID: doc.pages[2].id), String(repeating: "x", count: 200))
        let up = try await engineB.run(options: options, mode: .quick)
        XCTAssertFalse(up.fullScan)
        XCTAssertEqual(up.uploaded, 1)
        counter.reset()
        let down = try await engineA.run(options: options, mode: .quick)
        XCTAssertFalse(down.fullScan)
        XCTAssertEqual(down.downloaded, 1)
        XCTAssertEqual(pkgA.readInk(pageID: doc.pages[2].id)?.count, 200)
        XCTAssertEqual(counter.recursiveLists, 0)
        XCTAssertEqual(counter.lists, 1)
        XCTAssertEqual(counter.stats, 1)

        // A whole new notebook, then its deletion, travel the same way.
        let other = NotebookDocument(title: "새 노트", pageCount: 4)
        let otherB = try NotebookPackage.create(in: libB.root, document: other)
        for page in other.pages { try otherB.writeInk(Data(repeating: 2, count: 50), pageID: page.id) }
        _ = try await engineB.run(options: options, mode: .quick)
        counter.reset()
        let created = try await engineA.run(options: options, mode: .quick)
        XCTAssertFalse(created.fullScan)
        XCTAssertEqual(created.downloaded, 5)
        XCTAssertEqual(counter.recursiveLists, 0)
        XCTAssertEqual(try NotebookPackage(url: libA.url(for: "/새 노트.inknote")).readDocument().id, other.id)

        try libB.delete("/새 노트.inknote")
        let removed = try await engineB.run(options: options, mode: .quick)
        XCTAssertFalse(removed.fullScan)
        XCTAssertEqual(removed.deletedRemote, 1)
        let gone = try await engineA.run(options: options, mode: .quick)
        XCTAssertFalse(gone.fullScan)
        XCTAssertEqual(gone.deletedLocal, 1)
        XCTAssertFalse(libA.exists("/새 노트.inknote"))

        // Both sides agree with a full look at the NAS.
        let checkA = try await engineA.run(options: options)
        let checkB = try await engineB.run(options: options)
        XCTAssertEqual(checkA.transferred, 0)
        XCTAssertEqual(checkB.transferred, 0)
        XCTAssertTrue(checkA.conflicts.isEmpty && checkB.conflicts.isEmpty)
    }

    func testQuickPassReportsConflicts() async throws {
        let (engineA, libA) = device("A")
        let (engineB, libB) = device("B")
        try Data("v1".utf8).write(to: libA.url(for: "/a.txt"))
        var eager = options
        eager.downloadOnDemand = false
        _ = try await engineA.run(options: eager)
        _ = try await engineB.run(options: eager)
        try bump(libA.url(for: "/a.txt"), "from A")
        try bump(libB.url(for: "/a.txt"), "from B, longer")
        _ = try await engineA.run(options: eager, mode: .quick)
        let report = try await engineB.run(options: eager, mode: .quick)
        XCTAssertFalse(report.fullScan)
        XCTAssertEqual(report.conflicts.map(\.path), ["/a.txt"])
        // Still a conflict on the next quick pass (the snapshot remembers the NAS version).
        let again = try await engineB.run(options: eager, mode: .quick)
        XCTAssertEqual(again.conflicts.map(\.path), ["/a.txt"])
        XCTAssertEqual(again.uploaded, 0)
        await engineB.resolve("/a.txt", with: .keepRemote)
        let resolved = try await engineB.run(options: eager, mode: .quick)
        XCTAssertTrue(resolved.conflicts.isEmpty)
        XCTAssertEqual(try String(contentsOf: libB.url(for: "/a.txt"), encoding: .utf8), "from A")
    }

    func testQuickPassDoesNotOverwriteChangesMadeOutsideTheApp() async throws {
        let (engineA, libA) = device("A")
        try Data("v1".utf8).write(to: libA.url(for: "/a.txt"))
        try Data("keep".utf8).write(to: libA.url(for: "/b.txt"))
        _ = try await engineA.run(options: options)
        // Edited on the NAS directly (File Station, a PC…): no journal mentions it.
        let nasRoot = dir.sub("nas").appendingPathComponent("home/Notes")
        try bump(nasRoot.appendingPathComponent("a.txt"), "edited on the NAS")
        try Data("new on the NAS".utf8).write(to: nasRoot.appendingPathComponent("c.txt"))

        // A quick pass cannot know…
        let blind = try await engineA.run(options: options, mode: .quick)
        XCTAssertFalse(blind.fullScan)
        XCTAssertEqual(blind.transferred, 0)
        // …but before it overwrites the file it checks, and switches to a full pass.
        try bump(libA.url(for: "/a.txt"), "edited here")
        let report = try await engineA.run(options: options, mode: .quick)
        XCTAssertTrue(report.fullScan)
        XCTAssertEqual(report.uploaded, 0)
        XCTAssertEqual(report.conflicts.map(\.path), ["/a.txt"])
        XCTAssertEqual(try String(contentsOf: nasRoot.appendingPathComponent("a.txt"), encoding: .utf8), "edited on the NAS")
        let placeholders = await engineA.placeholders(in: "/")
        XCTAssertEqual(placeholders.map(\.fileName), ["c.txt"])
    }

    func testQuickPassChecksBeforeDeletingAFolderOnTheNAS() async throws {
        let (engineA, libA) = device("A")
        let folder = try libA.createFolder(named: "강의", in: "/")
        try Data("x".utf8).write(to: libA.url(for: folder + "/a.txt"))
        _ = try await engineA.run(options: options)
        let nasRoot = dir.sub("nas").appendingPathComponent("home/Notes")
        try Data("added on the NAS".utf8).write(to: nasRoot.appendingPathComponent("강의/b.txt"))
        try libA.delete(folder)
        let report = try await engineA.run(options: options, mode: .quick)
        XCTAssertTrue(report.fullScan)
        // The folder survives because something in it changed on the NAS.
        let kept = try await nas.stat("/home/Notes/강의/b.txt")
        XCTAssertNotNil(kept)
    }

    private func notebook(in lib: LibraryFileSystem, title: String) throws {
        let doc = NotebookDocument(title: title, pageCount: 1)
        let package = try NotebookPackage.create(in: lib.url(for: "/"), document: doc)
        try package.writeInk(Data(repeating: 1, count: 100), pageID: doc.pages[0].id)
    }

    func testGatewayOutageIsWaitedOut() async throws {
        // The NAS's web service is away for longer than the ordinary retries cover (502).
        let flaky = FailingUploads(nas, failures: 4, error: .server(status: 502, message: "Upload"))
        let root = dir.sub("device-A")
        let engine = SyncEngine(remote: flaky, localRoot: root, remoteRoot: "/home/Notes",
                                stateURL: dir.url.appendingPathComponent("state-A.json"), deviceName: "A",
                                retryDelays: [0.01, 0.01], outageDelays: [0.01, 0.01, 0.01, 0.01])
        try notebook(in: LibraryFileSystem(root: root), title: "국어")
        let report = try await engine.run(options: options)
        XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")
        XCTAssertEqual(report.uploaded, 2)
        XCTAssertEqual(flaky.attempts, 6)   // 4 refused + 2 files
    }

    func testLongGatewayOutageIsWaitedForOnlyOncePerPass() async throws {
        let flaky = FailingUploads(nas, failures: 1000, error: .server(status: 502, message: "Upload"))
        let root = dir.sub("device-A")
        let engine = SyncEngine(remote: flaky, localRoot: root, remoteRoot: "/home/Notes",
                                stateURL: dir.url.appendingPathComponent("state-A.json"), deviceName: "A",
                                retryDelays: [0.01, 0.01], outageDelays: [0.01, 0.01, 0.01])
        try notebook(in: LibraryFileSystem(root: root), title: "국어")
        let report = try await engine.run(options: options)
        XCTAssertEqual(report.errors.count, 2)
        XCTAssertEqual(report.uploaded, 0)
        XCTAssertTrue(report.errors[0].contains("502"), report.errors[0])
        XCTAssertEqual(flaky.attempts, 4 + 1)   // the first file waits it out, the second is tried once

        // The NAS is back: the next pass uploads what was left.
        flaky.recover()
        let second = try await engine.run(options: options)
        XCTAssertTrue(second.errors.isEmpty, "\(second.errors)")
        XCTAssertEqual(second.uploaded, 2)
    }

    func testOrdinaryServerErrorsKeepTheShortRetry() async throws {
        let flaky = FailingUploads(nas, failures: 1000, error: .server(status: 500, message: nil))
        let root = dir.sub("device-A")
        let engine = SyncEngine(remote: flaky, localRoot: root, remoteRoot: "/home/Notes",
                                stateURL: dir.url.appendingPathComponent("state-A.json"), deviceName: "A",
                                retryDelays: [0.01, 0.01], outageDelays: [0.01, 0.01, 0.01])
        try notebook(in: LibraryFileSystem(root: root), title: "국어")
        let report = try await engine.run(options: options)
        XCTAssertEqual(report.errors.count, 2)
        XCTAssertEqual(flaky.attempts, 6)   // three attempts per file
    }

    private func put(_ text: String, at url: URL, age: TimeInterval) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    func testLocalNamesAreSyncedPrecomposed() async throws {
        // Apple file systems hand names back decomposed; they must not travel that way.
        let (engine, _) = device("A")
        let nfd = "내신".decomposedStringWithCanonicalMapping
        XCTAssertFalse(RemotePath.isPrecomposed(nfd))
        XCTAssertTrue(nfd == "내신")   // equal as strings, different on a Linux NAS
        try put("x", at: dir.sub("device-A").appendingPathComponent(nfd).appendingPathComponent("a.pdf"), age: 0)
        let local = await engine.scanLocal()
        XCTAssertEqual(local.count, 2)
        for entry in local.values {
            XCTAssertTrue(RemotePath.isPrecomposed(entry.path), entry.path)
        }
        XCTAssertTrue(local.keys.allSatisfy(RemotePath.isPrecomposed))
    }

    func testDecomposedTwinsOnTheNASAreMerged() async throws {
        let fm = FileManager.default
        let root = dir.sub("nas").appendingPathComponent("home").appendingPathComponent("Notes")
        func nfd(_ s: String) -> String { s.decomposedStringWithCanonicalMapping }
        // Android wrote "내신" precomposed; an older iPad version uploaded into a decomposed twin.
        try put("old", at: root.appendingPathComponent("내신/가.inknote/document.json"), age: 500)
        try put("same", at: root.appendingPathComponent("내신/가.inknote/keep.ink"), age: 100)
        let twin = root.appendingPathComponent(nfd("내신"))
        try put("new!", at: twin.appendingPathComponent(nfd("가.inknote")).appendingPathComponent("document.json"), age: 50)
        try put("older", at: twin.appendingPathComponent(nfd("가.inknote")).appendingPathComponent("keep.ink"), age: 900)
        try put("only here", at: twin.appendingPathComponent(nfd("국어")).appendingPathComponent(nfd("정리.pdf")), age: 10)
        // A folder that exists only decomposed.
        try put("pdf", at: root.appendingPathComponent(nfd("학원")).appendingPathComponent("c.pdf"), age: 10)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).count, 3)

        let (engine, lib) = device("A")
        let report = try await engine.run(options: options)
        XCTAssertTrue(report.errors.isEmpty, "\(report.errors)")

        let names = try fm.contentsOfDirectory(atPath: root.path).filter { !FileNaming.isIgnored($0) }
        XCTAssertEqual(names.count, 2, "\(names)")
        let all = try await nas.listRecursive("/home/Notes")
        XCTAssertEqual(all.count, 8, "\(all.map(\.path))")   // 내신, 가.inknote + 2 files, 국어, 정리.pdf, 학원, c.pdf
        for item in all { XCTAssertTrue(RemotePath.isPrecomposed(item.path), item.path) }
        func text(_ rel: String) throws -> String {
            String(decoding: try Data(contentsOf: root.appendingPathComponent(rel)), as: UTF8.self)
        }
        XCTAssertEqual(try text("내신/가.inknote/document.json"), "new!")   // the newer one stays
        XCTAssertEqual(try text("내신/가.inknote/keep.ink"), "same")
        XCTAssertEqual(try text("내신/국어/정리.pdf"), "only here")
        XCTAssertEqual(try text("학원/c.pdf"), "pdf")
        // The notebook came down merged.
        let local = try Data(contentsOf: lib.url(for: "/내신/가.inknote/document.json"))
        XCTAssertEqual(String(decoding: local, as: UTF8.self), "new!")

        // Nothing left to merge: a second pass is quiet.
        let second = try await engine.run(options: options)
        XCTAssertEqual(second.transferred, 0)
        XCTAssertTrue(second.errors.isEmpty, "\(second.errors)")
    }

    func testOlderStateFileKeepsItsRecords() throws {
        let json = """
        {"version":1,"records":{"/a.txt":{"isDirectory":false,"localSig":"2:1000","remoteSig":"s:2:1","remoteSize":2}},
         "conflicts":{},"resolutions":{}}
        """
        let state = try NotebookDocument.decoder.decode(SyncState.self, from: Data(json.utf8))
        XCTAssertEqual(state.records["/a.txt"]?.remoteSig, "s:2:1")
        XCTAssertNil(state.remote)
        XCTAssertFalse(state.deviceID.isEmpty)
        let again = try NotebookDocument.decoder.decode(SyncState.self, from: NotebookDocument.encoder.encode(state))
        XCTAssertEqual(again, state)
    }
}

final class ChangeJournalTests: XCTestCase {
    func testJournalKeepsTheLatestEntryPerPathAndKnowsItsReach() {
        var journal = ChangeJournal(device: "d", name: "iPad")
        journal.record("/a")
        journal.record("/b")
        journal.record("/a")
        XCTAssertEqual(journal.entries.map(\.p), ["/b", "/a"])
        XCTAssertEqual(journal.seq, 3)
        XCTAssertEqual(journal.changes(after: 0), ["/b", "/a"])
        XCTAssertEqual(journal.changes(after: 2), ["/a"])
        XCTAssertEqual(journal.changes(after: 3), [])
        XCTAssertNil(journal.changes(after: 9))   // a journal that started over

        for i in 0..<(ChangeJournal.maxEntries + 10) { journal.record("/f\(i)") }
        XCTAssertEqual(journal.entries.count, ChangeJournal.maxEntries)
        XCTAssertNil(journal.changes(after: 3))   // too far back: entries were dropped
        XCTAssertEqual(journal.changes(after: journal.first - 1)?.count, ChangeJournal.maxEntries)
        XCTAssertEqual(journal.changes(after: journal.seq - 1), ["/f\(ChangeJournal.maxEntries + 9)"])
    }

    func testJournalFormatIsSharedWithAndroid() throws {
        let json = #"{"format":1,"device":"abc","name":"Galaxy Tab","seq":7,"first":3,"entries":[{"s":3,"p":"/a.pdf"},{"s":7,"p":"/n.inknote/pages/1.ink"}],"future":true}"#
        let journal = try JSONDecoder().decode(ChangeJournal.self, from: Data(json.utf8))
        XCTAssertEqual(journal.fileName, "abc.json")
        XCTAssertEqual(journal.changes(after: 2), ["/a.pdf", "/n.inknote/pages/1.ink"])
        XCTAssertNil(journal.changes(after: 1))
    }

    func testRemoteStampKeepsTheSignature() {
        let date = Date(timeIntervalSince1970: 1_790_000_000.9996)
        for item in [RemoteItem(path: "/a", isDirectory: false, size: 12, modified: date),
                     RemoteItem(path: "/a", isDirectory: false, size: 12, modified: date, etag: "v2"),
                     RemoteItem(path: "/a", isDirectory: true)] {
            XCTAssertEqual(RemoteStamp(item).item(path: "/a").signature, item.signature)
        }
    }
}

/// Counts the requests a sync pass makes.
final class CountingFileSystem: RemoteFileSystem, @unchecked Sendable {
    private let base: RemoteFileSystem
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    init(_ base: RemoteFileSystem) { self.base = base }

    private func count(_ key: String) {
        lock.lock(); counts[key, default: 0] += 1; lock.unlock()
    }

    private func value(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[key] ?? 0
    }

    func reset() {
        lock.lock(); counts = [:]; lock.unlock()
    }

    var lists: Int { value("list") }
    var recursiveLists: Int { value("listRecursive") }
    var stats: Int { value("stat") }
    var downloads: Int { value("download") }

    func list(_ path: String) async throws -> [RemoteItem] {
        count("list")
        return try await base.list(path)
    }

    func listRecursive(_ path: String) async throws -> [RemoteItem] {
        count("listRecursive")
        return try await base.listRecursive(path)
    }

    func stat(_ path: String) async throws -> RemoteItem? {
        count("stat")
        return try await base.stat(path)
    }

    func download(_ path: String, to localURL: URL) async throws {
        count("download")
        try await base.download(path, to: localURL)
    }

    func upload(from localURL: URL, to path: String, modified: Date?) async throws -> RemoteItem? {
        try await base.upload(from: localURL, to: path, modified: modified)
    }

    func createDirectory(_ path: String) async throws { try await base.createDirectory(path) }
    func delete(_ path: String) async throws { try await base.delete(path) }
    func move(_ from: String, to: String) async throws { try await base.move(from, to: to) }

    func testConnection(probeWrite: Bool, in folder: String) async throws -> ServerInfo {
        try await base.testConnection(probeWrite: probeWrite, in: folder)
    }
}

/// A NAS whose uploads fail a number of times before they work again.
final class FailingUploads: RemoteFileSystem, @unchecked Sendable {
    private let base: RemoteFileSystem
    private let error: RemoteError
    private let lock = NSLock()
    private var remaining: Int
    private var tried = 0

    init(_ base: RemoteFileSystem, failures: Int, error: RemoteError) {
        self.base = base
        self.remaining = failures
        self.error = error
    }

    var attempts: Int {
        lock.lock(); defer { lock.unlock() }
        return tried
    }

    func recover() {
        lock.lock(); remaining = 0; lock.unlock()
    }

    func list(_ path: String) async throws -> [RemoteItem] { try await base.list(path) }
    func stat(_ path: String) async throws -> RemoteItem? { try await base.stat(path) }
    func download(_ path: String, to localURL: URL) async throws { try await base.download(path, to: localURL) }

    func upload(from localURL: URL, to path: String, modified: Date?) async throws -> RemoteItem? {
        // The change journal is uploaded too; only the library's files count here.
        let counted = !RemotePath.components(path).contains(where: FileNaming.isIgnored)
        lock.lock()
        if counted { tried += 1 }
        let fail = counted && remaining > 0
        if fail { remaining -= 1 }
        lock.unlock()
        if fail { throw error }
        return try await base.upload(from: localURL, to: path, modified: modified)
    }

    func createDirectory(_ path: String) async throws { try await base.createDirectory(path) }
    func delete(_ path: String) async throws { try await base.delete(path) }
    func move(_ from: String, to: String) async throws { try await base.move(from, to: to) }

    func testConnection(probeWrite: Bool, in folder: String) async throws -> ServerInfo {
        try await base.testConnection(probeWrite: probeWrite, in: folder)
    }
}
