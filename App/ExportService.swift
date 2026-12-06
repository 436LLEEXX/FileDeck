import Foundation
import Photos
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
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: .video, fileURL: url, options: options)
            }
        } catch {
            throw ExportError.saveFailed(error.localizedDescription)
        }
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
}
