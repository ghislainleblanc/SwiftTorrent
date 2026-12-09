import Foundation

enum RatioPolicy {
    static func shouldStop(complete: Bool, uploaded: Int64, downloaded: Int64) -> Bool {
        TorrentBridge.shouldStopComplete(complete, uploaded: uploaded, downloaded: downloaded)
    }
}
