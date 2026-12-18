#if DEBUG
import Foundation

/// Both the hosted Swift tests and the UI tests launch the app delegate.
enum AppTestConfiguration {
    static let isTesting: Bool = {
        let process = ProcessInfo.processInfo
        return process.arguments.contains("-SwiftTorrentUITesting")
            || process.environment["XCTestConfigurationFilePath"] != nil
            || process.environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    static func engine() -> LibtorrentEngine? {
        guard isTesting else { return nil }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTorrent-Test-" + UUID().uuidString)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)

        return LibtorrentEngine(root: root.appendingPathComponent("State"), downloads: downloads, localOnly: true)
    }
}
#endif
