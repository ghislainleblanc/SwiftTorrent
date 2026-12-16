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
    case invalidFile, duplicate
    case deletionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a readable .torrent file smaller than 16 MB."
        case .duplicate: "This torrent is already in your list."
        case .deletionFailed(let reason): "Swift Torrent couldn’t finish deleting the torrent’s files.\n\(reason)"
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
    func destination(for id: String) async -> URL?
    func shutdown() async throws
}

extension TorrentEngine {
    func takeDeletionFailure() async -> TransferFailure? { nil }

    func updates() -> AsyncStream<Result<[TransferSnapshot], Error>> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    do { continuation.yield(.success(try await snapshots())) }
                    catch { continuation.yield(.failure(error)) }
                    if let failure = await takeDeletionFailure() {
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
    private var tick = 0
    private var stopped = false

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
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: manifest.path) else { return }

        records = try JSONDecoder().decode([TransferRecord].self, from: Data(contentsOf: manifest))
        var failures: [String] = []

        for record in records {
            do {
                let source = try record.magnetURL.map { Data($0.absoluteString.utf8) }
                    ?? Data(contentsOf: metadata(record.id))
                _ = try bridge.add(source,
                    destination: record.destination.path, resumePath: resume(record.id).path,
                    paused: record.paused || record.ratioStopped,
                    uploaded: record.uploaded, downloaded: record.downloaded)
            } catch { failures.append(error.localizedDescription) }
        }

        if !failures.isEmpty {
            throw NSError(domain: "SwiftTorrent", code: 1,
                userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "\n")])
        }
    }

    func add(_ url: URL) throws {
        guard !stopped else { return }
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
        guard !records.contains(where: { $0.id == id }) else { throw TransferFailure.duplicate }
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
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    func snapshots() throws -> [TransferSnapshot] {
        guard !stopped else { return [] }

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

        tick += 1
        if tick % 10 == 0 || policyChanged {
            try save()
            bridge.checkpoint()
        }
        return values
    }

    func setPaused(_ paused: Bool, id: String) throws {
        guard let index = records.firstIndex(where: { $0.id == id }),
              !records[index].ratioStopped else { return }

        let previous = records[index].paused
        records[index].paused = paused
        do { try save() } catch { records[index].paused = previous; throw error }

        bridge.setPaused(paused, identifier: id)
        bridge.checkpoint()
    }

    func remove(_ id: String, deleteFiles: Bool) throws {
        guard !stopped, let index = records.firstIndex(where: { $0.id == id }) else { return }
        let previous = records
        records.remove(at: index)
        do { try save() } catch { records = previous; throw error }

        bridge.remove(id, deleteFiles: deleteFiles)
        try? FileManager.default.removeItem(at: metadata(id))
        try? FileManager.default.removeItem(at: resume(id))
    }

    func takeDeletionFailure() async -> TransferFailure? {
        bridge.takeDeletionFailures().map(TransferFailure.deletionFailed)
    }

    func destination(for id: String) -> URL? {
        records.first { $0.id == id }?.destination
    }

    func shutdown() throws {
        guard !stopped else { return }

        _ = try snapshots()
        try save()
        stopped = true
        bridge.shutdown()
    }
}
