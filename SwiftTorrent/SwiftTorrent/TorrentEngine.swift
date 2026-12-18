import Darwin
import Foundation

struct TransferSnapshot: Codable, Identifiable, Sendable {
    let id: String
    var name: String
    var progress: Double
    var downloaded: Int64
    var uploaded: Int64
    var downloadRate: Int64
    var uploadRate: Int64
    var total: Int64
    var status: String
    var paused: Bool
    var ratioStopped: Bool
    var error: String
    var unavailablePieces: Int = 0
    var recoveryHint: String?
    var canDeleteFiles: Bool = false
}

struct TransferRecord: Codable, Identifiable, Sendable {
    let id: String
    let destination: URL
    var paused: Bool
    var ratioStopped: Bool
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var magnetURL: URL?
}

enum TransferFailure: LocalizedError {
    case invalidFile, duplicate, mismatchedMetadata
    case manifestUnavailable(String)
    case deletionFailed(String)
    case checkpointFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a readable .torrent file smaller than 16 MB."
        case .duplicate: "This torrent is already in your list."
        case .mismatchedMetadata: "The saved metadata doesn’t match this transfer."
        case .manifestUnavailable(let reason): "Swift Torrent couldn’t load transfers.json. Your saved list was left untouched.\n\(reason)"
        case .deletionFailed(let reason): "Swift Torrent couldn’t finish deleting the torrent’s files.\n\(reason)"
        case .checkpointFailed(let reason): "Swift Torrent couldn’t save transfer progress.\n\(reason)"
        }
    }
}

protocol TorrentEngine: Sendable {
    func restore() async throws
    func add(_ url: URL) async throws
    func snapshots() async throws -> [TransferSnapshot]
    func setPaused(_ paused: Bool, id: String) async throws
    func remove(_ id: String, deleteFiles: Bool) async throws
    func takeDeletionFailure() async -> TransferFailure?
    func takeCheckpointFailure() async -> TransferFailure?
    func destination(for id: String) async -> URL?
    func shutdown() async throws
    func quitWithoutSaving() async
}

extension TorrentEngine {
    func takeDeletionFailure() async -> TransferFailure? { nil }
    func takeCheckpointFailure() async -> TransferFailure? { nil }

    func updates() -> AsyncStream<Result<[TransferSnapshot], Error>> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    do { continuation.yield(.success(try await snapshots())) }
                    catch { continuation.yield(.failure(error)) }
                    if let failure = await takeCheckpointFailure() {
                        continuation.yield(.failure(failure))
                    }

                    // A checkpoint error must not stop polling and ratio enforcement.
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { break }
                }

                continuation.finish()
            }

            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// All native session access and disk work is serialized outside the UI actor.
actor LibtorrentEngine: TorrentEngine {
    private let bridge: TorrentBridge
    private let root: URL
    private let downloads: URL
    private var records: [TransferRecord] = []
    private var failedRestores: [String: String] = [:]
    private var tick = 0
    private enum Phase { case awaitingRestore, ready, quitting, stopped }
    private var phase = Phase.awaitingRestore

    init(root: URL, downloads: URL, localOnly: Bool = false) {
        bridge = TorrentBridge(localOnly: localOnly)
        self.root = root
        self.downloads = downloads
    }

    private var manifest: URL { root.appendingPathComponent("transfers.json") }

    private func metadata(_ id: String) -> URL { root.appendingPathComponent(id + ".torrent") }

    private func resume(_ id: String) -> URL { root.appendingPathComponent(id + ".resume") }

    private func save() throws {
        try JSONEncoder().encode(records).write(to: manifest, options: .atomic)
    }

    func restore() throws {
        guard phase == .awaitingRestore else { return }
        let decoded: [TransferRecord]
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            do {
                decoded = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: manifest))
            } catch CocoaError.fileReadNoSuchFile {
                decoded = []
            }
        } catch {
            throw TransferFailure.manifestUnavailable(error.localizedDescription)
        }
        guard Set(decoded.map(\.id)).count == decoded.count else {
            throw TransferFailure.manifestUnavailable("The saved list contains duplicate transfer identifiers.")
        }
        records = decoded

        // A bad individual torrent must not stop the other records from running.
        phase = .ready
        for record in records {
            do {
                guard !record.id.contains("/") else { throw TransferFailure.mismatchedMetadata }
                let source = try record.magnetURL.map { Data($0.absoluteString.utf8) }
                    ?? Data(contentsOf: metadata(record.id))
                guard try bridge.inspect(source) == record.id else { throw TransferFailure.mismatchedMetadata }
                _ = try bridge.add(source,
                    destination: record.destination.path, resumePath: resume(record.id).path,
                    paused: record.paused || record.ratioStopped,
                    uploaded: record.uploaded, downloaded: record.downloaded)
            } catch {
                failedRestores[record.id] = error.localizedDescription
            }
        }
    }

    func add(_ url: URL) throws {
        guard phase != .stopped && phase != .quitting else { return }
        guard phase == .ready else { throw TransferFailure.manifestUnavailable("Restore the list before adding transfers.") }
        let isMagnet = url.scheme?.lowercased() == "magnet"
        guard isMagnet || (url.isFileURL && url.pathExtension.lowercased() == "torrent") else {
            throw TransferFailure.invalidFile
        }

        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }

        let data: Data
        if isMagnet {
            data = Data(url.absoluteString.utf8)
        } else {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 16 * 1024 * 1024 else { throw TransferFailure.invalidFile }
            data = try Data(contentsOf: url)
        }
        let id = try bridge.inspect(data)
        if let index = records.firstIndex(where: { $0.id == id }) {
            guard failedRestores[id] != nil else { throw TransferFailure.duplicate }
            try repair(index, data: data, magnet: isMagnet ? url : nil)
            return
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // An exclusively created folder protects existing Downloads contents.
        var destination = downloads.appendingPathComponent("Torrent-" + String(id.prefix(12)))
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = downloads.appendingPathComponent("Torrent-" + UUID().uuidString)
        }

        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            if !isMagnet { try data.write(to: metadata(id), options: .atomic) }
            _ = try bridge.add(data, destination: destination.path,
                resumePath: resume(id).path, paused: true, uploaded: 0, downloaded: 0)
            records.append(TransferRecord(id: id, destination: destination, paused: false, ratioStopped: false,
                magnetURL: isMagnet ? url : nil))
            try save()
            bridge.setPaused(false, identifier: id)
        } catch {
            bridge.remove(id, deleteFiles: false)
            records.removeAll { $0.id == id }
            // Roll back only an empty folder. Other files may have appeared during import.
            destination.withUnsafeFileSystemRepresentation { path in
                if let path { _ = rmdir(path) }
            }
            throw error
        }
    }

    private func repair(_ index: Int, data: Data, magnet: URL?) throws {
        let record = records[index]
        let id = record.id
        // Keep the original folder, counters and pause policy. Start only after
        // both the replacement source and its manifest entry are durable.
        _ = try bridge.add(data, destination: record.destination.path, resumePath: resume(id).path,
            paused: true, uploaded: record.uploaded, downloaded: record.downloaded)
        do {
            if magnet == nil { try data.write(to: metadata(id), options: .atomic) }
            records[index].magnetURL = magnet
            try save()
        } catch {
            records[index] = record
            bridge.remove(id, deleteFiles: false)
            throw error
        }
        failedRestores[id] = nil
        if !record.paused && !record.ratioStopped { bridge.setPaused(false, identifier: id) }
    }

    private func readSnapshots() throws -> (values: [TransferSnapshot], policyChanged: Bool) {
        var values = try JSONDecoder().decode([TransferSnapshot].self, from: bridge.snapshots())
        var policyChanged = false

        for index in values.indices {
            guard let recordIndex = records.firstIndex(where: { $0.id == values[index].id }) else { continue }

            if records[recordIndex].ratioStopped {
                values[index].ratioStopped = true
                values[index].status = "Complete — ratio reached"
            }

            policyChanged = policyChanged || records[recordIndex].ratioStopped != values[index].ratioStopped
            records[recordIndex].ratioStopped = values[index].ratioStopped
            records[recordIndex].downloaded = values[index].downloaded
            records[recordIndex].uploaded = values[index].uploaded
        }

        for record in records {
            guard let reason = failedRestores[record.id] else { continue }
            values.append(TransferSnapshot(id: record.id, name: record.destination.lastPathComponent,
                progress: 0, downloaded: record.downloaded, uploaded: record.uploaded,
                downloadRate: 0, uploadRate: 0, total: 0, status: "Restore failed", paused: true,
                ratioStopped: record.ratioStopped, error: reason,
                recoveryHint: record.magnetURL == nil
                    ? "Add the original .torrent file again to restore this transfer."
                    : "Open a magnet link for the entire torrent to restore this transfer."))
        }
        return (values, policyChanged)
    }

    func snapshots() throws -> [TransferSnapshot] {
        guard phase == .ready else { return [] }
        let (values, policyChanged) = try readSnapshots()
        tick += 1
        if tick % 10 == 0 || policyChanged {
            try save()
            bridge.checkpoint()
        }
        return values
    }

    func setPaused(_ paused: Bool, id: String) throws {
        guard phase == .ready, failedRestores[id] == nil, let index = records.firstIndex(where: { $0.id == id }),
              !records[index].ratioStopped else { return }

        let previous = records[index].paused
        records[index].paused = paused
        do { try save() } catch { records[index].paused = previous; throw error }

        bridge.setPaused(paused, identifier: id)
        bridge.checkpoint()
    }

    func remove(_ id: String, deleteFiles: Bool) throws {
        guard phase == .ready, let index = records.firstIndex(where: { $0.id == id }) else { return }
        if deleteFiles && (failedRestores[id] != nil || !bridge.canDeleteFiles(for: id)) {
            throw TransferFailure.deletionFailed("Wait for the torrent file list or restore the transfer before deleting its files.")
        }
        let previous = records
        records.remove(at: index)
        do { try save() } catch { records = previous; throw error }

        bridge.remove(id, deleteFiles: deleteFiles)
        failedRestores[id] = nil
        // A damaged state entry may be a directory. Never delete it recursively.
        if !id.contains("/") {
            for url in [metadata(id), resume(id)] {
                url.withUnsafeFileSystemRepresentation { path in
                    if let path { _ = unlink(path) }
                }
            }
        }
    }

    func takeDeletionFailure() async -> TransferFailure? {
        bridge.takeDeletionFailures().map(TransferFailure.deletionFailed)
    }

    func takeCheckpointFailure() async -> TransferFailure? {
        bridge.takeCheckpointFailures().map(TransferFailure.checkpointFailed)
    }

    func destination(for id: String) -> URL? {
        records.first { $0.id == id }?.destination
    }

    func shutdown() throws {
        guard phase != .stopped else { return }
        if phase != .awaitingRestore {
            phase = .quitting
            var failures: [String] = []
            do {
                _ = try readSnapshots()
                try save()
            } catch {
                failures.append(error.localizedDescription)
            }
            if let reason = bridge.checkpointForShutdown() { failures.append(reason) }
            if !failures.isEmpty { throw TransferFailure.checkpointFailed(failures.joined(separator: "\n")) }
        }
        close()
    }

    func quitWithoutSaving() {
        close()
    }

    private func close() {
        guard phase != .stopped else { return }
        phase = .stopped
        bridge.close()
    }
}
