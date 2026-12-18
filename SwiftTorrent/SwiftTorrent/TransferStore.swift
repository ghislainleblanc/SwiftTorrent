import Foundation
import Observation

@MainActor @Observable
final class TransferStore {
    private(set) var transfers: [TransferSnapshot] = []
    private var generalError: String?
    private var pendingDeletionMessage: String?
    var errorMessage: String? {
        get {
            let messages = [generalError, pendingDeletionMessage].compactMap { $0 }
            return messages.isEmpty ? nil : messages.joined(separator: "\n\n")
        }
        set {
            generalError = newValue
            if newValue == nil { pendingDeletionMessage = nil }
        }
    }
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
            // Consume deletion errors here so cancellation cannot discard a
            // failure buffered in the update stream just before quitting.
            if let failure = await engine.takeDeletionFailure() { recordDeletionFailure(failure) }
        }
    }

    private func recordDeletionFailure(_ failure: TransferFailure) {
        pendingDeletionMessage = [pendingDeletionMessage, failure.localizedDescription]
            .compactMap { $0 }.joined(separator: "\n")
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

    @discardableResult
    func shutdown(shouldRetry: (String) -> Bool) async -> String? {
        isReady = false
        while true {
            do {
                try await engine.shutdown()
                break
            } catch {
                if !shouldRetry(error.localizedDescription) {
                    await engine.quitWithoutSaving()
                    break
                }
            }
        }
        // Closing the session releases the final disk jobs and can itself
        // complete a pending deletion after polling has stopped.
        if let failure = await engine.takeDeletionFailure() { recordDeletionFailure(failure) }
        return pendingDeletionMessage
    }
}
