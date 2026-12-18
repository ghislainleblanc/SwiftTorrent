import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store: TransferStore
    private var updateTask: Task<Void, Never>?
    private var terminating = false

    override init() {
        let files = FileManager.default
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftTorrent", isDirectory: true)
        let downloads = files.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

        #if DEBUG
        let engine = AppTestConfiguration.engine() ?? LibtorrentEngine(root: support, downloads: downloads)
        #else
        let engine = LibtorrentEngine(root: support, downloads: downloads)
        #endif

        store = TransferStore(engine: engine)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateTask = Task { await store.run() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { await store.open(urls) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }

        terminating = true
        updateTask?.cancel()

        Task {
            await updateTask?.value
            let deletionFailure = await store.shutdown { reason in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Couldn’t save all transfers before quitting"
                alert.informativeText = "\(reason)\n\nTransfers are paused. Quitting now may lose recent progress."
                alert.addButton(withTitle: "Retry")
                alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
                return alert.runModal() != .alertSecondButtonReturn
            }
            if let deletionFailure {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Some downloaded files could not be deleted"
                alert.informativeText = deletionFailure
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }

        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct SwiftTorrentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Swift Torrent", id: "main") {
            ContentView(store: delegate.store)
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 820, height: 540)
    }
}
