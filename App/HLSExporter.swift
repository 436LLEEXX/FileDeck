import Foundation
import AVFoundation

/// 下载并封装 HLS，保留 AVFoundation 用于分片引擎不支持的清单布局。
enum HLSExporter {

    /// 部分 CDN 会校验 UA / Referer，拿不到就直接 403
    private static let headerKey = "AVURLAssetHTTPHeaderFieldsKey"

    static func export(
        remoteURL: URL,
        headers: [String: String]?,
        outputURL: URL,
        allowSilent: Bool,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Remuxer.Inspection {
        do {
            return try await HLSSegmentTransfer.export(remoteURL: remoteURL, headers: headers, outputURL: outputURL,
                                                       allowSilent: allowSilent, progress: progress)
        } catch HLSPlaylist.Failure.unsupported {
            return try await exportNative(remoteURL: remoteURL, headers: headers, outputURL: outputURL,
                                          allowSilent: allowSilent, progress: progress)
        }
    }

    private static func exportNative(
        remoteURL: URL,
        headers: [String: String]?,
        outputURL: URL,
        allowSilent: Bool,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> Remuxer.Inspection {
        let options: [String: Any] = {
            guard let headers, !headers.isEmpty else { return [:] }
            return [headerKey: headers]
        }()
        let asset = AVURLAsset(url: remoteURL, options: options)

        // 先确认真的是 HLS 且有视频轨，避免把错误页面当视频导出
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw SourceFailure.noPlayableStream("播放列表里没有视频轨，可能已失效或需要登录")
        }

        try? FileManager.default.removeItem(at: outputURL)

        // 优先 passthrough：不重新编码，速度快、画质无损
        do {
            try await run(asset: asset, outputURL: outputURL,
                          preset: AVAssetExportPresetPassthrough, progress: progress)
        } catch {
            AppLog.debug(AppLog.download, "HLS passthrough 失败，改用最高质量转码：\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: outputURL)
            try await run(asset: asset, outputURL: outputURL,
                          preset: AVAssetExportPresetHighestQuality, progress: progress)
        }

        return try await Remuxer.inspect(fileURL: outputURL, expectsAudio: !allowSilent)
    }

    private final class Box: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
    }

    private static func run(
        asset: AVAsset,
        outputURL: URL,
        preset: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw SourceFailure.remuxFailed("当前设备无法创建 HLS 导出会话")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        let box = Box(exporter)
        try await withTaskCancellationHandler {
            try await awaitExport(box, progress: progress)
        } onCancel: {
            box.session.cancelExport()
        }
    }

    private static func awaitExport(
        _ box: Box, progress: (@Sendable (Double) -> Void)?
    ) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var didResume = false

            // 进度轮询：AVAssetExportSession 没有代理回调，只能定时读 progress
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler {
                guard let progress else { return }
                let value = Double(box.session.progress)
                if value > 0 { progress(value) }
            }
            timer.resume()

            box.session.exportAsynchronously {
                timer.cancel()

                lock.lock()
                if didResume {
                    lock.unlock()
                    return
                }
                didResume = true
                lock.unlock()

                switch box.session.status {
                case .completed:
                    progress?(1.0)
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
