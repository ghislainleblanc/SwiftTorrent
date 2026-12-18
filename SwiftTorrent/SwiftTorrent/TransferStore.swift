import Foundation
import Observation

@MainActor @Observable
final class TransferStore {
    private(set) var transfers: [TransferSnapshot] = []
    var errorMessage: String?
    private(set) var isReady = false

    private let engine: any TorrentEngine
    private var pendingOpenURLs: [URL] = []

    init(engine: any TorrentEngine) { self.engine = engine }

    func run() async {
        do { try await engine.restore() }
        catch {
            errorMessage = error.localizedDescription
            if case TransferFailure.manifestUnavailable = error { return }
        }

        guard !Task.isCancelled else { return }
        isReady = true

        // Finder can deliver files before saved transfers have finished restoring.
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll()
        if !urls.isEmpty { await add(urls) }

        for await update in engine.updates() {
            switch update {
            case .success(let snapshots): transfers = snapshots
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    func refresh() async {
        do { transfers = try await engine.snapshots() }
        catch { errorMessage = error.localizedDescription }
    }

    func open(_ urls: [URL]) async {
        guard isReady else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }

        await add(urls)
    }

    func add(_ urls: [URL]) async {
        for url in urls {
            do { try await engine.add(url) }
            catch { errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)" }
        }

        await refresh()
    }

    func toggle(_ transfer: TransferSnapshot) async {
        do { try await engine.setPaused(!transfer.paused, id: transfer.id) }
        catch { errorMessage = error.localizedDescription }

        await refresh()
    }

    func remove(_ id: String, deleteFiles: Bool = false) async {
        do { try await engine.remove(id, deleteFiles: deleteFiles) }
        catch { errorMessage = error.localizedDescription }

        await refresh()
    }

    func destination(_ id: String) async -> URL? { await engine.destination(for: id) }

    func shutdown(shouldRetry: (String) -> Bool) async {
        isReady = false
        while true {
            do {
                try await engine.shutdown()
                return
            } catch {
                if !shouldRetry(error.localizedDescription) {
                    await engine.quitWithoutSaving()
                    return
                }
            }
        }
    }
}
