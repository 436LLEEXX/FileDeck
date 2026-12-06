import ActivityKit
import Foundation

struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var activeCount: Int
        var progressPercent: Int?
        var phase: Phase
        var receivedBytes: Int64 = 0
    }

    enum Phase: String, Codable {
        case downloading
        case waiting
        case completed
    }

    var startedAt: Date
}
