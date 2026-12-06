import SwiftUI
import AVFoundation
import ImageIO
import QuickLookThumbnailing

struct FileThumbnailSource: Hashable, Sendable {
    let url: URL
    let kind: LocalFileItem.Kind
    let modified: Date
    let size: Int64

    init?(url: URL, kind: LocalFileItem.Kind, modified: Date, size: Int64) {
        guard url.isFileURL, [.image, .gif, .video, .pdf].contains(kind), size > 0 else { return nil }
        self.url = url
        self.kind = kind
        self.modified = modified
        self.size = size
    }

    var cacheKey: NSString {
        "\(url.path)\n\(modified.timeIntervalSinceReferenceDate)\n\(size)" as NSString
    }
}

@MainActor
private final class FileThumbnailCache {
    static let shared = FileThumbnailCache()

    private final class Result: NSObject {
        let image: UIImage?
        init(_ image: UIImage?) { self.image = image }
    }

    private let cache = NSCache<NSString, Result>()
    private var pending: [FileThumbnailSource: Task<UIImage?, Never>] = [:]

    private init() {
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 180
    }

    func image(for source: FileThumbnailSource) async -> UIImage? {
        let key = source.cacheKey
        if let hit = cache.object(forKey: key) { return hit.image }
        if let task = pending[source] { return await task.value }
        let task = Task.detached(priority: .utility) { await Self.render(source) }
        pending[source] = task
        let image = await task.value
        let cg = image?.cgImage
        cache.setObject(Result(image), forKey: key, cost: (cg?.bytesPerRow ?? 1) * (cg?.height ?? 1))
        pending[source] = nil
        return image
    }

    private nonisolated static func render(_ source: FileThumbnailSource) async -> UIImage? {
        if source.kind == .image || source.kind == .gif {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 192
            ]
            if let entry = CGImageSourceCreateWithURL(source.url as CFURL, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(entry, 0, options as CFDictionary) {
                return UIImage(cgImage: image)
            }
        } else if source.kind == .video {
            let asset = AVURLAsset(url: source.url)
            if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 192, height: 192)
                generator.appliesPreferredTrackTransform = true
                let point = CMTime(seconds: min(duration * 0.15, 2), preferredTimescale: 600)
                if let frame = try? await generator.image(at: point) { return UIImage(cgImage: frame.image) }
            }
        }
        let request = QLThumbnailGenerator.Request(fileAt: source.url, size: CGSize(width: 160, height: 120),
                                                    scale: 1, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    }
}

struct FileRowThumbnail: View {
    let source: FileThumbnailSource?
    let icon: String
    var isFolder = false

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(isFolder ? Theme.accentSoft : Theme.card)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isFolder ? Theme.accent : Theme.textSecondary)
            }
        }
        .frame(width: 54, height: 42)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline.opacity(0.8)) }
        .accessibilityHidden(true)
        .task(id: source) {
            image = nil
            guard let source else { return }
            let thumbnail = await FileThumbnailCache.shared.image(for: source)
            guard !Task.isCancelled else { return }
            image = thumbnail
        }
    }
}
