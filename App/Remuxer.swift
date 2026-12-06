import Foundation
import AVFoundation

/// 本地无损封装（remux）。
///
/// 硬约束（对应需求「视频源有独立音轨时，需要保证成品有声音」）：
/// - 合并前必须拿到音轨，否则直接失败；
/// - 导出后必须重新检查成品轨道，没有音轨就删文件并报 `audioTrackMissing`；
/// - 时长异常（0 或过短）同样视为失败，不允许展示「完成」。
enum Remuxer {

    struct Inspection {
        let duration: Double
        let hasAudio: Bool
        let hasVideo: Bool
    }

    static func merge(videoURL: URL, audioURL: URL, outputURL: URL, alignCapturedTracks: Bool = false) async throws -> Inspection {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        if alignCapturedTracks {
            guard try await !videoAsset.load(.hasProtectedContent), try await !audioAsset.load(.hasProtectedContent) else {
                throw SourceFailure.remuxFailed("网页媒体带有内容保护")
            }
        }

        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        guard let sourceVideo = videoTracks.first else {
            throw SourceFailure.noPlayableStream("下载到的视频分片不含视频轨，格式可能不被系统支持")
        }
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        guard let sourceAudio = audioTracks.first else {
            throw SourceFailure.audioTrackMissing
        }

        let timeRange: CMTimeRange
        if alignCapturedTracks {
            let videoRange = try await sampleRange(sourceVideo, asset: videoAsset, type: .video)
            let audioRange = try await sampleRange(sourceAudio, asset: audioAsset, type: .audio)
            timeRange = videoRange.intersection(audioRange)
        } else {
            let videoDuration = try await videoAsset.load(.duration)
            let audioDuration = try await audioAsset.load(.duration)
            timeRange = CMTimeRange(start: .zero, duration: CMTimeMinimum(videoDuration, audioDuration))
        }
        guard timeRange.duration.seconds > 0.5 else {
            throw SourceFailure.remuxFailed("音视频轨道没有足够的共同播放区间")
        }

        guard let compositionVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ), let compositionAudio = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SourceFailure.remuxFailed("无法创建合成轨道")
        }

        try compositionVideo.insertTimeRange(timeRange, of: sourceVideo, at: .zero)
        try compositionAudio.insertTimeRange(timeRange, of: sourceAudio, at: .zero)

        if let transform = try? await sourceVideo.load(.preferredTransform) {
            compositionVideo.preferredTransform = transform
        }

        try? FileManager.default.removeItem(at: outputURL)
        let preset = alignCapturedTracks ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        guard let exporter = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw SourceFailure.remuxFailed("当前设备无法创建导出会话")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        try await runExport(exporter)
        try Task.checkCancellation()
        return try await inspect(fileURL: outputURL, expectsAudio: true)
    }

    private static func sampleRange(_ track: AVAssetTrack, asset: AVAsset, type: AVMediaType) async throws -> CMTimeRange {
        let range = try await track.load(.timeRange)
        // AVFoundation can include the leading timestamp gap of a late fragment in the declared track range.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw SourceFailure.remuxFailed("无法读取捕获的媒体时间戳") }
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer() else {
            throw SourceFailure.remuxFailed(type == .audio ? "音轨没有可播放片段" : "视频轨没有可播放片段")
        }
        defer { reader.cancelReading() }
        let first = CMSampleBufferGetPresentationTimeStamp(sample)
        let start = first.isNumeric ? CMTimeMaximum(range.start, first) : range.start
        return CMTimeRange(start: start, end: range.end)
    }

    /// 单文件（已是 muxed）也要校验，避免平台给出无声视频却显示成功
    static func inspect(fileURL: URL, expectsAudio: Bool) async throws -> Inspection {
        let asset = AVURLAsset(url: fileURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)

        guard !videoTracks.isEmpty else {
            throw SourceFailure.noPlayableStream("文件不含视频轨")
        }
        if expectsAudio, audioTracks.isEmpty {
            throw SourceFailure.audioTrackMissing
        }
        guard duration.seconds > 0.5 else {
            throw SourceFailure.remuxFailed("成品时长为 0")
        }
        return Inspection(duration: duration.seconds, hasAudio: !audioTracks.isEmpty, hasVideo: true)
    }

    /// AVAssetExportSession 不是 Sendable，用一个盒子显式承接跨闭包访问
    private final class ExportBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
    }

    private static func runExport(_ exporter: AVAssetExportSession) async throws {
        let box = ExportBox(exporter)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var didResume = false

            box.session.exportAsynchronously {
                lock.lock()
                if didResume {
                    lock.unlock()
                    return
                }
                didResume = true
                lock.unlock()

                switch box.session.status {
                case .completed:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: SourceFailure.cancelled)
                default:
                    let detail = box.session.error?.localizedDescription
                        ?? "导出未完成（status=\(box.session.status.rawValue)）"
                    continuation.resume(throwing: SourceFailure.remuxFailed(detail))
                }
            }
        }
    }
}
