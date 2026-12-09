#if DEBUG
import Foundation

/// Keeps UI automation separate from real transfers and public peers.
enum AppTestConfiguration {
    static func engine() -> LibtorrentEngine? {
        guard ProcessInfo.processInfo.arguments.contains("-SwiftTorrentUITesting") else { return nil }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTorrent-UI-" + UUID().uuidString)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

        return LibtorrentEngine(root: root.appendingPathComponent("State"), downloads: downloads, localOnly: true)
    }
}
#endif
