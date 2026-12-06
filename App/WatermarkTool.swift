import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Security

enum WatermarkMode: String, CaseIterable, Identifiable, Sendable {
    case local, ai
    var id: String { rawValue }
    var title: String { self == .local ? "普通 · 本机" : "AI · 高质量" }
}

struct WatermarkArea: Sendable, Equatable, Identifiable {
    var id: Double { time }
    let time: Double
    let rect: CGRect // Unit coordinates from the top left of the oriented media.

    static func rect(at time: Double, areas: [Self]) -> CGRect? {
        guard let first = areas.first, let last = areas.last else { return nil }
        if time <= first.time { return first.rect }
        guard let next = areas.firstIndex(where: { $0.time >= time }), next > 0 else { return last.rect }
        let a = areas[next - 1]
        let b = areas[next]
        let amount = (time - a.time) / max(b.time - a.time, 0.001)
        return CGRect(x: a.rect.minX + amount * (b.rect.minX - a.rect.minX),
                      y: a.rect.minY + amount * (b.rect.minY - a.rect.minY),
                      width: a.rect.width + amount * (b.rect.width - a.rect.width),
                      height: a.rect.height + amount * (b.rect.height - a.rect.height))
    }

    static func pixels(_ rect: CGRect, in extent: CGRect) -> CGRect {
        CGRect(x: extent.minX + rect.minX * extent.width,
               y: extent.minY + (1 - rect.maxY) * extent.height,
               width: rect.width * extent.width, height: rect.height * extent.height)
            .integral.intersection(extent)
    }
}

enum WatermarkTool {
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let repairKernel = CIKernel(source: """
    kernel vec4 repair(sampler inputImage, vec4 box, vec4 bounds) {
        vec2 p = destCoord();
        vec2 d1 = max(p - box.xy, vec2(0.0));
        vec2 d2 = max(box.zw - p, vec2(0.0));
        vec2 low = bounds.xy + vec2(0.5);
        vec2 high = bounds.zw - vec2(0.5);
        vec2 wl = step(low, box.xy - 1.0) / pow(d1 + 2.0, vec2(1.6));
        vec2 wr = step(box.zw + 1.0, high) / pow(d2 + 2.0, vec2(1.6));
        vec4 a = sample(inputImage, samplerTransform(inputImage, vec2(max(low.x, box.x - 1.5), p.y)));
        vec4 b = sample(inputImage, samplerTransform(inputImage, vec2(min(high.x, box.z + 1.5), p.y)));
        vec4 c = sample(inputImage, samplerTransform(inputImage, vec2(p.x, max(low.y, box.y - 1.5))));
        vec4 d = sample(inputImage, samplerTransform(inputImage, vec2(p.x, min(high.y, box.w + 1.5))));
        float weight = max(wl.x + wr.x + wl.y + wr.y, 0.0001);
        return (wl.x * a + wr.x * b + wl.y * c + wr.y * d) / weight;
    }
    """)

    static func process(_ source: URL, video: Bool, mode: WatermarkMode, areas: [WatermarkArea],
                        to directory: URL, report: @escaping @Sendable (String, Double?) -> Void) async throws -> URL {
        let areas = areas.sorted { $0.time < $1.time }
        guard let selection = areas.first, areas.allSatisfy({
            $0.time.isFinite && $0.time >= 0 && $0.rect.width > 0 && $0.rect.height > 0 &&
            CGRect(x: 0, y: 0, width: 1, height: 1).contains($0.rect) &&
            $0.rect.width * $0.rect.height < 0.98
        }) else { throw MediaToolkit.ToolError.badInput("请框选水印，并留出周围画面供修补") }

        let name = source.deletingPathExtension().lastPathComponent + "-去水印"
        let output = MediaToolkit.uniqueURL(name + (video ? ".mp4" : ".png"), in: directory)
        if mode == .ai {
            guard let key = WatermarkAPIKey.read() else { throw WatermarkAPI.Error.keyRequired }
            let api = WatermarkAPI(key: key)
            if video {
                let mask = directory.appendingPathComponent("watermark-mask.mp4")
                report("正在生成视频蒙版", 0)
                let normalized = directory.appendingPathComponent("watermark-source.mp4")
                let asset = AVURLAsset(url: source)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard let videoTrack = tracks.first else { throw MediaToolkit.ToolError.badInput("未找到可解码的视频") }
                // Give the remote models a normally oriented source and a matching upright mask.
                let transform = try await videoTrack.load(.preferredTransform)
                let sourceForUpload: URL
                if transform != .identity || source.pathExtension.lowercased() != "mp4" {
                    try await export(asset, to: normalized, areas: [], mask: false) { report("正在准备视频", $0 * 0.2) }
                    sourceForUpload = normalized
                } else {
                    sourceForUpload = source
                }
                try await exportMask(AVURLAsset(url: sourceForUpload), to: mask, areas: areas) {
                    report("正在生成视频蒙版", $0 * 0.25)
                }
                let processed = directory.appendingPathComponent("watermark-result.mp4")
                try await api.remove(source: sourceForUpload, mask: mask, video: true, to: processed, report: report)
                try await keepOriginalAudio(original: source, processed: processed, to: output)
            } else {
                let image = try loadImage(source)
                let normalized = directory.appendingPathComponent("watermark-source.png")
                let mask = directory.appendingPathComponent("watermark-mask.png")
                try png(image, to: normalized)
                try png(maskImage(extent: image.extent, rect: selection.rect, video: false), to: mask)
                let processed = directory.appendingPathComponent("watermark-result.png")
                try await api.remove(source: normalized, mask: mask, video: false, to: processed, report: report)
                try png(loadImage(processed), to: output)
            }
        } else if video {
            guard repairKernel != nil else { throw MediaToolkit.ToolError.failed("此设备无法启动本地视频修补") }
            try await export(AVURLAsset(url: source), to: output, areas: areas, mask: false) {
                report("正在修补视频", $0)
            }
        } else {
            let image = try loadImage(source)
            report("正在修补图片", nil)
            guard let repaired = repair(image, rect: selection.rect) else {
                throw MediaToolkit.ToolError.failed("无法修补所选区域")
            }
            try png(repaired, to: output)
        }
        return output
    }

    private static func loadImage(_ source: URL) throws -> CIImage {
        guard let image = CIImage(contentsOf: source, options: [.applyOrientationProperty: true]),
              !image.extent.isEmpty else { throw MediaToolkit.ToolError.badInput("无法读取图片") }
        return image
    }

    private static func png(_ image: CIImage, to url: URL) throws {
        try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: colorSpace)
    }

    private static func repair(_ image: CIImage, rect: CGRect) -> CIImage? {
        let bounds = image.extent
        let pixels = WatermarkArea.pixels(rect, in: bounds)
        guard !pixels.isEmpty, pixels.insetBy(dx: -2, dy: -2).contains(bounds) == false else { return nil }
        let area = pixels.insetBy(dx: -2, dy: -2).intersection(bounds)
        guard let patch = repairKernel?.apply(extent: pixels, roiCallback: { _, _ in area },
            arguments: [image, CIVector(x: pixels.minX, y: pixels.minY, z: pixels.maxX, w: pixels.maxY),
                        CIVector(x: bounds.minX, y: bounds.minY, z: bounds.maxX, w: bounds.maxY)]) else { return nil }
        return patch.composited(over: image).cropped(to: bounds)
    }

    private static func maskImage(extent: CGRect, rect: CGRect, video: Bool) -> CIImage {
        let foreground: CIColor = video ? .black : .white
        let background: CIColor = video ? .white : .black
        return CIImage(color: foreground).cropped(to: WatermarkArea.pixels(rect, in: extent))
            .composited(over: CIImage(color: background).cropped(to: extent))
    }

    private static func exportMask(_ asset: AVURLAsset, to output: URL, areas: [WatermarkArea],
                                   progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let source = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaToolkit.ToolError.badInput("未找到视频轨")
        }
        let composition = AVMutableComposition()
        try await insert(source, into: composition, type: .video)
        try await export(composition, to: output, areas: areas, mask: true, progress: progress)
    }

    private static func keepOriginalAudio(original: URL, processed: URL, to output: URL) async throws {
        let result = AVURLAsset(url: processed)
        let source = AVURLAsset(url: original)
        guard let video = try await result.loadTracks(withMediaType: .video).first else { throw WatermarkAPI.Error.invalidResponse }
        let audio = try await source.loadTracks(withMediaType: .audio)
        if audio.isEmpty {
            try FileManager.default.moveItem(at: processed, to: output)
            return
        }
        let duration = try await video.load(.timeRange).duration
        let composition = AVMutableComposition()
        try await insert(video, into: composition, type: .video)
        for track in audio {
            try await insert(track, into: composition, type: .audio, limit: duration)
        }
        if let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
           session.supportedFileTypes.contains(.mp4) {
            do {
                try await session.export(to: output, as: .mp4)
                return
            } catch {
                try? FileManager.default.removeItem(at: output)
            }
        }
        try await export(composition, to: output, areas: [], mask: false) { _ in }
    }

    private static func insert(_ source: AVAssetTrack, into composition: AVMutableComposition, type: AVMediaType,
                               limit: CMTime? = nil) async throws {
        guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaToolkit.ToolError.failed("无法创建媒体轨道")
        }
        let range = try await source.load(.timeRange)
        let duration = limit.map { CMTimeMinimum($0, range.duration) } ?? range.duration
        try track.insertTimeRange(CMTimeRange(start: range.start, duration: duration), of: source, at: .zero)
        if type == .video { track.preferredTransform = try await source.load(.preferredTransform) }
    }

    private static func export(_ asset: AVAsset, to output: URL, areas: [WatermarkArea], mask: Bool,
                               progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaToolkit.ToolError.failed("无法创建视频导出会话")
        }
        if !areas.isEmpty || !mask {
            let composition = try await AVVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
                let image = request.sourceImage
                guard let rect = WatermarkArea.rect(at: request.compositionTime.seconds, areas: areas) else {
                    request.finish(with: image, context: context)
                    return
                }
                if mask {
                    request.finish(with: maskImage(extent: image.extent, rect: rect, video: true), context: context)
                } else if let frame = repair(image, rect: rect) {
                    request.finish(with: frame, context: context)
                } else {
                    request.finish(with: MediaToolkit.ToolError.failed("视频中有无法修补的画面"))
                }
            })
            session.videoComposition = composition
        }
        try await MediaToolkit.runExport(session, to: output, fileType: .mp4, progress: progress)
    }
}

enum WatermarkAPIKey {
    private static let entry: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "FileDeck.watermark.fal",
        kSecAttrAccount as String: "api-key"
    ]

    static func read() -> String? {
        var query = entry
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    static func save(_ text: String) -> Bool {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            let status = SecItemDelete(entry as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard key.utf8.count <= 1024, key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return false }
        let value = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(entry as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = entry.merging(value) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}
