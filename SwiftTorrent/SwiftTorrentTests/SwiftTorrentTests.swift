import Foundation
import Testing
@testable import SwiftTorrent

struct SwiftTorrentTests {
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
        #expect(row.id == "0123456789012345678901234567890123456789")
        do {
            try await engine.add(magnet)
            Issue.record("Duplicate magnet accepted")
        } catch { #expect(error is TransferFailure) }
        try await engine.setPaused(true, id: row.id)
        try await engine.shutdown()

        let restored = LibtorrentEngine(root: root, downloads: downloads, localOnly: true)
        try await restored.restore()
        let restoredRows = try await restored.snapshots()
        #expect(restoredRows.count == 1)
        #expect(restoredRows.first?.id == row.id)
        #expect(restoredRows.first?.paused == true)
        let invalid = try #require(URL(string: "magnet:?dn=MissingHash"))
        await #expect(throws: (any Error).self) { try await restored.add(invalid) }
        let destination = try #require(await restored.destination(for: row.id))
        try await restored.remove(row.id, deleteFiles: true)
        try await restored.shutdown()
        #expect(!FileManager.default.fileExists(atPath: destination.path))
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

    enum ExtraContent: CaseIterable { case none, hiddenFile, unrelatedFolder, symlink }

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
        case .none: break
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
    func shutdown() {}
}
