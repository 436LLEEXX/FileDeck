import Foundation
import Photos
import AVFoundation
import UIKit

enum ExportError: LocalizedError {
    case photoPermissionDenied
    case fileMissing
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .photoPermissionDenied:
            return "没有相册写入权限，请在「设置 → 隐私与安全性 → 照片」中允许添加"
        case .fileMissing:
            return "文件不存在，可能已被移动或删除"
        case .saveFailed(let detail):
            return "保存失败：\(detail)"
        }
    }
}

/// 导出到系统相册。
/// 只申请 `.addOnly` 权限，不读取用户相册。
enum ExportService {

    static func canAddToPhotos(requestAccess: Bool) async -> Bool {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        let status = current == .notDetermined && requestAccess
            ? await PHPhotoLibrary.requestAuthorization(for: .addOnly) : current
        return status == .authorized || status == .limited
    }

    static func saveVideoToPhotos(_ url: URL, requestAccess: Bool = true) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ExportError.fileMissing
        }
        guard await canAddToPhotos(requestAccess: requestAccess) else {
            throw ExportError.photoPermissionDenied
        }

        var lastError: Error
        do {
            try await addVideoAsset(at: url)
            return
        } catch {
            lastError = error
            AppLog.error(AppLog.app, "相册原件导入失败：\(errorCode(error))")
            guard isInvalidResource(error) else {
                throw ExportError.saveFailed(errorCode(error))
            }
        }

        let asset = AVURLAsset(url: url)
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            try Task.checkCancellation()
            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("photos-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                try await exportForPhotos(asset, preset: preset, to: output)
            } catch {
                AppLog.error(AppLog.app, "相册视频导出失败（\(preset)）：\(errorCode(error))")
                continue
            }
            do {
                try await addVideoAsset(at: output)
                return
            } catch {
                lastError = error
                AppLog.error(AppLog.app, "相册导出后导入失败（\(preset)）：\(errorCode(error))")
                guard isInvalidResource(error) else { break }
            }
        }
        throw ExportError.saveFailed(errorCode(lastError))
    }

    static func saveImageToPhotos(data: Data) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw ExportError.photoPermissionDenied
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            }
        } catch {
            throw ExportError.saveFailed(error.localizedDescription)
        }
    }

    private static func addVideoAsset(at url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            request.addResource(with: .video, fileURL: url, options: options)
        }
    }

    private static func isInvalidResource(_ error: Error) -> Bool {
        let value = error as NSError
        return value.domain == PHPhotosErrorDomain && value.code == PHPhotosError.Code.invalidResource.rawValue
    }

    private static func errorCode(_ error: Error) -> String {
        let value = error as NSError
        return "\(value.localizedDescription)（\(value.domain) \(value.code)）"
    }

    private static func exportForPhotos(_ asset: AVAsset, preset: String, to output: URL) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: preset),
              exporter.supportedFileTypes.contains(.mp4) else {
            throw ExportError.saveFailed("视频无法导出为 MP4")
        }
        exporter.outputURL = output
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        try await run(exporter)
    }

    private static func run(_ exporter: AVAssetExportSession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: ExportError.saveFailed("导出已取消"))
                default:
                    let detail = exporter.error?.localizedDescription ?? "导出未完成"
                    continuation.resume(throwing: ExportError.saveFailed(detail))
                }
            }
        }
    }
}
