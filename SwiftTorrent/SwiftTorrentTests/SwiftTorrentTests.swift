import Foundation
import Testing
@testable import SwiftTorrent

struct SwiftTorrentTests {
    @Test func hostedTestsUseIsolatedAppConfiguration() {
        #expect(AppTestConfiguration.isTesting)
    }

    @Test(arguments: [
        (false, Int64(200), Int64(100), false),
        (true, 99, 100, false),
        (true, 100, 100, true),
        (true, 101, 100, true),
        (true, 0, 0, false),
        (true, 100, 0, false),
        (true, Int64.max, Int64.max, true)
    ])
    func ratioPolicy(complete: Bool, uploaded: Int64, downloaded: Int64, expected: Bool) {
        #expect(RatioPolicy.shouldStop(complete: complete, uploaded: uploaded, downloaded: downloaded) == expected)
    }

    @Test func streamContinuesAfterSnapshotError() async {
        let engine = FakeEngine()
        await engine.failNextSnapshot()
        var receivedFailure = false
        for await update in engine.updates() {
            switch update {
            case .failure: receivedFailure = true
            case .success:
                #expect(receivedFailure)
                return
            }
        }
        Issue.record("Updates stopped after an error")
    }

    @MainActor @Test func failedRestorePreservesManifestThroughPollingAndQuit() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let manifest = root.appendingPathComponent("transfers.json")
        let damaged = Data("[{\"id\":\"truncated\"".utf8)
        try damaged.write(to: manifest)
        let engine = LibtorrentEngine(root: root, downloads: root, localOnly: true)
        let store = TransferStore(engine: engine)
        let magnet = try #require(URL(string: "magnet:?xt=urn:btih:0123456789012345678901234567890123456789"))
        await store.open([magnet])
        let task = Task { await store.run() }
        let deadline = ContinuousClock.now + .seconds(5)
        while store.errorMessage == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await task.value
        #expect(!store.isReady)
        #expect(store.errorMessage?.contains("transfers.json") == true)
        for _ in 0..<10 { await store.refresh() }
        #expect(try Data(contentsOf: manifest) == damaged)
        await #expect(throws: TransferFailure.self) { try await engine.add(magnet) }
        try await engine.shutdown()
        #expect(try Data(contentsOf: manifest) == damaged)
    }

    @Test func duplicateManifestIDsPreventRestoreAndPreserveOriginalList() async throws {
        let fixture = try CheckpointFixture()
        defer { fixture.cleanup() }
        let original = fixture.engine()
        try await original.restore()
        try await original.add(fixture.torrent)
        try await original.shutdown()
        let list = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: fixture.manifest))
        let duplicate = try JSONEncoder().encode(list + list)
        try duplicate.write(to: fixture.manifest)
        let engine = fixture.engine()
        await #expect(throws: TransferFailure.self) { try await engine.restore() }
        #expect(try await engine.snapshots().isEmpty)
        await #expect(throws: TransferFailure.self) { try await engine.add(fixture.torrent) }
        try await engine.shutdown()
        #expect(try Data(contentsOf: fixture.manifest) == duplicate)
    }

    @Test func selectiveMagnetIsRejectedBeforeCreatingTransfer() async throws {
        let fixture = try CheckpointFixture()
        defer { fixture.cleanup() }
        let engine = fixture.engine()
        try await engine.restore()
        let magnet = try #require(URL(string: "magnet:?xt=urn:btih:0123456789012345678901234567890123456789&so=1"))
        await #expect(throws: (any Error).self) { try await engine.add(magnet) }
        #expect(try await engine.snapshots().isEmpty)
        try await engine.shutdown()
    }

    @Test func magnetImportsAndRestoresWithoutMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = directory.appendingPathComponent("state")
        let downloads = directory.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let magnet = try #require(URL(string:
            "magnet:?xt=urn:btih:0123456789012345678901234567890123456789&dn=Example"))
        let engine = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await engine.restore()
        try await engine.add(magnet)
        let rows = try await engine.snapshots()
        let row = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(!row.canDeleteFiles)
        #expect(row.id == "0123456789012345678901234567890123456789")
        do {
            try await engine.add(magnet)
            Issue.record("Duplicate magnet accepted")
        } catch { #expect(error is TransferFailure) }
        try await engine.setPaused(true, id: row.id)
        try await engine.shutdown()
        // A toggle queued behind shutdown must not touch the session or manifest.
        try await engine.setPaused(false, id: row.id)

        let restored = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await restored.restore()
        let restoredRows = try await restored.snapshots()
        #expect(restoredRows.count == 1)
        #expect(restoredRows.first?.id == row.id)
        #expect(restoredRows.first?.paused == true)
        let invalid = try #require(URL(string: "magnet:?dn=MissingHash"))
        await #expect(throws: (any Error).self) { try await restored.add(invalid) }
        let destination = try #require(await restored.destination(for: row.id))
        let payload = destination.appendingPathComponent("previously-downloaded.txt")
        try Data([1]).write(to: payload)
        #expect(restoredRows.first?.canDeleteFiles == false)
        await #expect(throws: TransferFailure.self) { try await restored.remove(row.id, deleteFiles: true) }
        #expect(try await restored.snapshots().first?.id == row.id)
        let records = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: root.appendingPathComponent("transfers.json")))
        #expect(records.map(\.id) == [row.id])
        try await restored.remove(row.id, deleteFiles: false)
        try await restored.shutdown()
        #expect(try Data(contentsOf: payload) == Data([1]))
        #expect(FileManager.default.fileExists(atPath: downloads.path))
    }

    @Test func recordRoundTrip() throws {
        let record = TransferRecord(id: "hash", destination: URL(fileURLWithPath: "/tmp/Downloads"),
            paused: true, ratioStopped: true)
        let result = try JSONDecoder().decode(TransferRecord.self, from: JSONEncoder().encode(record))
        #expect(result.id == record.id)
        #expect(result.destination == record.destination)
        #expect(result.paused && result.ratioStopped)
    }

    @MainActor @Test func storePropagatesEngineChangesAndErrors() async throws {
        let engine = FakeEngine()
        let store = TransferStore(engine: engine)
        await store.add([URL(fileURLWithPath: "/tmp/example.torrent")])
        #expect(store.transfers.count == 1)
        let transfer = try #require(store.transfers.first)
        await store.toggle(transfer)
        #expect(store.transfers.first?.paused == true)
        await store.remove(transfer.id)
        #expect(store.transfers.isEmpty)
        await engine.failNextImport()
        await store.add([URL(fileURLWithPath: "/tmp/bad.torrent")])
        #expect(store.errorMessage?.contains("bad.torrent") == true)
    }

    @Test func engineImportsRejectsDuplicatesAndRestoresPausedTransfer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("state")
        let downloads = directory.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("test.torrent")
        // Single-file v1 torrent: one byte, a single SHA-1 piece hash.
        var metadata = Data("d4:infod6:lengthi1e4:name8:test.txt12:piece lengthi16384e6:pieces20:".utf8)
        metadata.append(Data(repeating: 0, count: 20))
        metadata.append(Data("ee".utf8))
        try metadata.write(to: file)
        let engine = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await engine.restore()
        try await engine.add(file)
        let rows = try await engine.snapshots()
        let transfer = try #require(rows.first)
        #expect(rows.count == 1)
        let destination = try #require(await engine.destination(for: transfer.id))
        #expect(destination.deletingLastPathComponent().path == downloads.path)
        do {
            try await engine.add(file)
            Issue.record("Duplicate torrent accepted")
        } catch { #expect(error is TransferFailure) }
        try await engine.setPaused(true, id: transfer.id)
        try await engine.shutdown()
        try FileManager.default.removeItem(at: file)
        let restored = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await restored.restore()
        let restoredRows = try await restored.snapshots()
        #expect(restoredRows.count == 1)
        #expect(restoredRows.first?.paused == true)
        try await restored.remove(transfer.id, deleteFiles: false)
        #expect(FileManager.default.fileExists(atPath: destination.path))
        try metadata.write(to: file)
        try await restored.add(file)
        let secondDestination = try #require(await restored.destination(for: transfer.id))
        #expect(secondDestination.path != destination.path)
        try await restored.shutdown()
        let active = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await active.restore()
        #expect(try await active.snapshots().first?.paused == false)
        try await active.shutdown()
        // Corrupt resume data must fall back to metadata and preserve ratio-stop state.
        let manifest = root.appendingPathComponent("transfers.json")
        var records = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: manifest))
        records[0].ratioStopped = true
        records[0].downloaded = 100
        records[0].uploaded = 100
        try JSONEncoder().encode(records).write(to: manifest)
        try Data("corrupt".utf8).write(to: root.appendingPathComponent(transfer.id + ".resume"))
        let stopped = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await stopped.restore()
        let stoppedRows = try await stopped.snapshots()
        #expect(stoppedRows.first?.ratioStopped == true)
        #expect(stoppedRows.first?.paused == true)
        try await stopped.setPaused(false, id: transfer.id)
        #expect(try await stopped.snapshots().first?.paused == true)

        let payload = secondDestination.appendingPathComponent("test.txt")
        try Data([0]).write(to: payload)
        try Data([1]).write(to: secondDestination.appendingPathComponent(".DS_Store"))
        let store = await TransferStore(engine: stopped)
        await store.remove(transfer.id, deleteFiles: true)
        #expect(try await stopped.snapshots().isEmpty)
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: secondDestination.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            _ = try await stopped.snapshots()
        }
        #expect(!FileManager.default.fileExists(atPath: secondDestination.path))
        #expect(FileManager.default.fileExists(atPath: destination.path))
        #expect(!FileManager.default.fileExists(atPath: payload.path))
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await stopped.shutdown()
    }

    enum ExtraContent: CaseIterable {
        case none, hiddenFile, unrelatedFolder, symlink, linkedRoot, linkedParent, linkedFile
    }

    enum Replacement: CaseIterable { case beforeRemoval, afterRemoval, reimport }

    @MainActor @Test(arguments: Replacement.allCases)
    func deletionRejectsReplacementAndWarnsOnQuit(_ replacement: Replacement) async throws {
        let fixture = try CheckpointFixture()
        defer { fixture.cleanup() }
        let files = FileManager.default
        let engine = fixture.engine()
        try await engine.restore()
        try await engine.add(fixture.torrent)
        let row = try #require(try await engine.snapshots().first)
        #expect(row.canDeleteFiles)
        try await engine.setPaused(true, id: row.id)
        let destination = try #require(await engine.destination(for: row.id))
        let moved = fixture.directory.appendingPathComponent("moved")
        let payload = destination.appendingPathComponent("test.txt")
        try Data([1]).write(to: payload)
        if replacement != .beforeRemoval { try await engine.remove(row.id, deleteFiles: true) }
        try files.moveItem(at: destination, to: moved)
        if replacement == .reimport {
            try await engine.add(fixture.torrent)
            #expect(await engine.destination(for: row.id) == destination)
        } else {
            try files.createDirectory(at: destination, withIntermediateDirectories: false)
        }
        try Data([2]).write(to: payload)
        if replacement == .beforeRemoval { try await engine.remove(row.id, deleteFiles: true) }

        let store = TransferStore(engine: engine)
        let warning = await store.shutdown { _ in
            Issue.record("Deletion errors should not prompt for a checkpoint retry.")
            return false
        }
        #expect(warning?.contains(destination.lastPathComponent) == true)
        #expect(try Data(contentsOf: payload) == Data([2]))
        #expect(try Data(contentsOf: moved.appendingPathComponent("test.txt")) == Data([1]))
    }

    @Test(arguments: ExtraContent.allCases)
    func deleteFilesCleansNestedFoldersWithFinderMetadata(extra: ExtraContent) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let torrent = directory.appendingPathComponent("example.torrent")
        // A single payload file at book/sub/test.txt.
        var metadata = Data(("d4:infod5:filesld6:lengthi1e4:pathl3:sub8:test.txteee" +
            "4:name4:book12:piece lengthi16384e6:pieces20:").utf8)
        metadata.append(Data(repeating: 0, count: 20))
        metadata.append(Data("ee".utf8))
        try metadata.write(to: torrent)

        let engine = LibtorrentEngine(root: directory.appendingPathComponent("state"), downloads: directory, localOnly: true)
        try await engine.restore()
        try await engine.add(torrent)
        let id = try #require(try await engine.snapshots().first?.id)
        try await engine.setPaused(true, id: id)
        let destination = try #require(await engine.destination(for: id))
        let nested = destination.appendingPathComponent("book/sub")
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        let payload = nested.appendingPathComponent("test.txt")
        if extra == .linkedRoot || extra == .linkedParent || extra == .linkedFile {
            let outside = directory.appendingPathComponent("unrelated")
            let folder = extra == .linkedRoot ? outside.appendingPathComponent("book/sub") : outside
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let original = folder.appendingPathComponent("test.txt")
            try Data([7]).write(to: original)
            let link = extra == .linkedRoot ? destination : (extra == .linkedParent ? nested : payload)
            let target = extra == .linkedFile ? original : outside
            if files.fileExists(atPath: link.path) { try files.removeItem(at: link) }
            try files.createSymbolicLink(at: link, withDestinationURL: target)
            try await engine.remove(id, deleteFiles: true)
            try await engine.shutdown()
            #expect(await engine.takeDeletionFailure() != nil)
            #expect(try Data(contentsOf: original) == Data([7]))
            #expect(try files.destinationOfSymbolicLink(atPath: link.path) == target.path)
            return
        }
        try Data([0]).write(to: payload)
        try Data([1]).write(to: destination.appendingPathComponent(".DS_Store"))
        let finderFile = nested.appendingPathComponent(".DS_Store")
        let hiddenFile = nested.appendingPathComponent(".keep")
        let unrelated = destination.appendingPathComponent("personal")
        if extra == .symlink {
            try files.createSymbolicLink(at: finderFile, withDestinationURL: torrent)
        } else {
            try Data([1]).write(to: finderFile)
        }
        if extra == .hiddenFile { try Data([2]).write(to: hiddenFile) }
        if extra == .unrelatedFolder {
            try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        }

        try await engine.remove(id, deleteFiles: true)
        try await engine.shutdown()
        if let failure = await engine.takeDeletionFailure() { Issue.record(failure) }
        #expect(!files.fileExists(atPath: payload.path))
        #expect(files.fileExists(atPath: destination.path) == (extra != .none))
        switch extra {
        case .none, .linkedRoot, .linkedParent, .linkedFile: break
        case .hiddenFile:
            #expect(try Data(contentsOf: hiddenFile) == Data([2]))
            #expect(files.fileExists(atPath: finderFile.path))
        case .unrelatedFolder:
            #expect(files.fileExists(atPath: unrelated.path))
            #expect(!files.fileExists(atPath: nested.path))
        case .symlink:
            #expect(try files.destinationOfSymbolicLink(atPath: finderFile.path) == torrent.path)
            #expect(try Data(contentsOf: torrent) == metadata)
        }
    }

    @Test func missingMetadataCanBeRepairedOrRemovedWithoutLosingFiles() async throws {
        let fixture = try CheckpointFixture()
        defer { fixture.cleanup() }
        let original = fixture.engine()
        try await original.restore()
        try await original.add(fixture.torrent)
        let id = try #require(try await original.snapshots().first?.id)
        let destination = try #require(await original.destination(for: id))
        try await original.setPaused(true, id: id)
        try await original.shutdown()

        let files = FileManager.default
        let metadata = fixture.root.appendingPathComponent(id + ".torrent")
        try files.removeItem(at: metadata)
        let payload = destination.appendingPathComponent("test.txt")
        try Data([42]).write(to: payload)
        var records = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: fixture.manifest))
        records[0].downloaded = 123
        records[0].uploaded = 45
        try JSONEncoder().encode(records).write(to: fixture.manifest)

        let engine = fixture.engine()
        try await engine.restore()
        let failed = try #require(try await engine.snapshots().first)
        #expect(failed.id == id && failed.recoveryHint != nil)
        #expect(!failed.error.isEmpty)
        await #expect(throws: TransferFailure.self) { try await engine.remove(id, deleteFiles: true) }
        try await engine.add(fixture.torrent)
        let repaired = try #require(try await engine.snapshots().first)
        #expect(repaired.recoveryHint == nil && repaired.paused)
        #expect(repaired.downloaded == 123 && repaired.uploaded == 45)
        #expect(await engine.destination(for: id) == destination)
        #expect(try Data(contentsOf: metadata) == Data(contentsOf: fixture.torrent))
        try await engine.shutdown()

        try Data("broken".utf8).write(to: metadata)
        let relaunched = fixture.engine()
        try await relaunched.restore()
        #expect(try await relaunched.snapshots().first?.recoveryHint != nil)
        try await relaunched.remove(id, deleteFiles: false)
        #expect(try await relaunched.snapshots().isEmpty)
        #expect(try Data(contentsOf: payload) == Data([42]))
        try await relaunched.shutdown()
    }

    @Test func resumeWriteFailureReachesUpdatesAndQuitCanRetry() async throws {
        let fixture = try CheckpointFixture()
        defer { fixture.cleanup() }
        let engine = fixture.engine()
        try await engine.restore()
        try await engine.add(fixture.torrent)
        let id = try #require(try await engine.snapshots().first?.id)
        let resume = fixture.root.appendingPathComponent(id + ".resume")
        try fixture.blockWrite(to: resume)
        try await engine.setPaused(true, id: id)
        var reported = false
        var continued = false
        for await update in engine.updates().prefix(6) {
            switch update {
            case .failure(TransferFailure.checkpointFailed): reported = true
            case .failure(let error): Issue.record(error)
            case .success(let rows):
                if reported && rows.first?.paused == true { continued = true }
            }
            if continued { break }
        }
        #expect(reported && continued)
        await #expect(throws: TransferFailure.self) { try await engine.shutdown() }
        try FileManager.default.removeItem(at: resume)
        try await engine.shutdown()
        #expect(try !Data(contentsOf: resume).isEmpty)
    }

    @MainActor @Test func quitRetriesBothSavesWhenManifestIsBlocked() async throws {
        let fixture = try CheckpointFixture()
        defer { fixture.cleanup() }
        let engine = fixture.engine()
        try await engine.restore()
        try await engine.add(fixture.torrent)
        let id = try #require(try await engine.snapshots().first?.id)
        let resume = fixture.root.appendingPathComponent(id + ".resume")
        try FileManager.default.removeItem(at: fixture.manifest)
        try fixture.blockWrite(to: fixture.manifest)
        let store = TransferStore(engine: engine)
        var attempts = 0
        await store.shutdown { reason in
            attempts += 1
            #expect(reason.contains("transfers.json"))
            #expect(FileManager.default.fileExists(atPath: resume.path))
            try? FileManager.default.removeItem(at: fixture.manifest)
            return attempts == 1
        }
        #expect(attempts == 1)
        let records = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: fixture.manifest))
        #expect(records.map(\.id) == [id])
    }

    @MainActor @Test(arguments: [true, false])
    func quitOnlyRepeatsUnacknowledgedDeletionErrors(acknowledged: Bool) async throws {
        let engine = FakeEngine()
        let store = TransferStore(engine: engine)
        await engine.failDeletion()
        let task = Task { await store.run() }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while store.errorMessage == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await task.value
        store.errorMessage = "Another error"
        #expect(store.errorMessage?.contains("Another error") == true)
        #expect(store.errorMessage?.contains("Folder changed") == true)
        if acknowledged { store.errorMessage = nil }
        let warning = await store.shutdown { _ in false }
        #expect((warning == nil) == acknowledged)
        if !acknowledged { #expect(warning?.contains("Folder changed") == true) }
    }

    @MainActor @Test func quitAnywayRequiresExplicitChoice() async {
        let engine = FakeEngine()
        let store = TransferStore(engine: engine)
        await engine.failShutdown()
        await engine.failDeletion()
        var asked = false
        let warning = await store.shutdown { reason in
            #expect(reason.contains("Disk full"))
            asked = true
            return false
        }
        #expect(asked)
        #expect(await engine.forcedQuit)
        #expect(warning?.contains("Folder changed") == true)
    }

    @Test func engineRejectsInvalidMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("invalid.torrent")
        try Data("invalid".utf8).write(to: file)
        let engine = LibtorrentEngine(root: directory.appendingPathComponent("state"), downloads: directory, localOnly: true)
        try await engine.restore()
        do {
            try await engine.add(file)
            Issue.record("Invalid torrent accepted")
        } catch { }
        #expect(try await engine.snapshots().isEmpty)
        try await engine.shutdown()
    }
}

private struct CheckpointFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var root: URL { directory.appendingPathComponent("state") }
    var manifest: URL { root.appendingPathComponent("transfers.json") }
    var torrent: URL { directory.appendingPathComponent("fixture.torrent") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var metadata = Data("d4:infod6:lengthi1e4:name8:test.txt12:piece lengthi16384e6:pieces20:".utf8)
        metadata.append(Data(repeating: 0, count: 20))
        metadata.append(Data("ee".utf8))
        try metadata.write(to: torrent)
    }

    func engine() -> LibtorrentEngine {
        LibtorrentEngine(root: root, downloads: directory, localOnly: true)
    }

    func blockWrite(to url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data([1]).write(to: url.appendingPathComponent("keep"))
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

private actor FakeEngine: TorrentEngine {
    private var rows: [TransferSnapshot] = []
    private var failing = false
    private var snapshotFailure = false
    func failNextSnapshot() { snapshotFailure = true }
    func failNextImport() { failing = true }
    func restore() {}
    func add(_ url: URL) throws {
        if failing { throw TransferFailure.invalidFile }
        rows.append(TransferSnapshot(id: "test", name: "Example", progress: 0.5,
            downloaded: 100, uploaded: 20, downloadRate: 10, uploadRate: 2, total: 200,
            status: "Downloading", paused: false, ratioStopped: false, error: ""))
    }
    func snapshots() throws -> [TransferSnapshot] {
        if snapshotFailure { snapshotFailure = false; throw TransferFailure.invalidFile }
        return rows
    }
    func setPaused(_ paused: Bool, id: String) {
        rows[0].paused = paused
        rows[0].status = paused ? "Paused" : "Downloading"
    }
    func remove(_ id: String, deleteFiles: Bool) { rows.removeAll { $0.id == id } }
    func destination(for id: String) -> URL? { nil }
    private var deletionFailure: TransferFailure?
    func failDeletion() { deletionFailure = .deletionFailed("Folder changed") }
    func takeDeletionFailure() async -> TransferFailure? {
        defer { deletionFailure = nil }
        return deletionFailure
    }
    private var shutdownFailure = false
    private(set) var forcedQuit = false
    func failShutdown() { shutdownFailure = true }
    func shutdown() throws {
        if shutdownFailure { throw TransferFailure.checkpointFailed("Disk full") }
    }
    func quitWithoutSaving() { forcedQuit = true }
}
