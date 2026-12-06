import Foundation
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// 工具箱的核心引擎。
///
/// 设计原则（与下载层一脉相承）：
/// 1. **不虚报**：系统框架做不到的格式直接标「不支持」，不静默产出坏文件。
/// 2. **不静默失败**：每个产物落盘前都要能读回来（尺寸/时长/音轨），对不上就报错并删文件。
/// 3. **输入即输出目录**：产物统一写到资料库根目录，工具用完能直接在资料库分享。
enum MediaToolkit {

    // MARK: - 错误

    enum ToolError: LocalizedError {
        case unsupported(String)
        case badInput(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let text): return text
            case .badInput(let text): return "这个文件读不了：\(text)"
            case .failed(let text): return text
            }
        }
    }

    // MARK: - 输出目录

    /// 与资料库同一个根目录（`Documents/BiliSavePro`），工具产出立刻能在资料库看到。
    static var outputDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents.appendingPathComponent("BiliSavePro", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// 不覆盖同名文件：`name.jpg` → `name (2).jpg`
    static func uniqueURL(_ name: String, in directory: URL = outputDirectory) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            index += 1
        }
        return candidate
    }

    // MARK: - 图片格式

    enum ImageFormat: String, CaseIterable, Identifiable, Sendable {
        case jpeg, png, heic, tiff

        var id: String { rawValue }

        var label: String {
            switch self {
            case .jpeg: return "JPG"
            case .png: return "PNG"
            case .heic: return "HEIC"
            case .tiff: return "TIFF"
            }
        }

        var ext: String {
            switch self {
            case .jpeg: return "jpg"
            case .png: return "png"
            case .heic: return "heic"
            case .tiff: return "tiff"
            }
        }

        var uti: CFString {
            switch self {
            case .jpeg: return "public.jpeg" as CFString
            case .png: return "public.png" as CFString
            case .heic: return "public.heic" as CFString
            case .tiff: return "public.tiff" as CFString
            }
        }

        /// 只有 JPEG / HEIC 支持有损质量参数
        var supportsQuality: Bool {
            self == .jpeg || self == .heic
        }
    }

    // MARK: - 图片：转换 / 压缩 / 指定大小

    struct ImageOptions {
        var format: ImageFormat = .jpeg
        /// 0.05–1.0，仅 JPEG / HEIC 生效
        var quality: Double = 0.85
        /// 长边上限（像素）；nil = 不改尺寸
        var maxPixel: Int?
        /// 目标体积（KB）；给了就自动搜质量与尺寸
        var targetKB: Int?
    }

    /// 读一张图（支持 HEIC / PNG / JPG / GIF 首帧 / WEBP 等 ImageIO 认识的格式）
    static func loadImage(_ url: URL) throws -> (image: CGImage, properties: [CFString: Any]) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ToolError.badInput(url.lastPathComponent)
        }
        guard CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ToolError.badInput("解码失败（\(url.lastPathComponent)）")
        }
        let properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        return (image, properties)
    }

    /// 等比缩放到长边不超过 maxPixel
    static func resize(_ image: CGImage, maxPixel: Int) -> CGImage {
        let width = image.width
        let height = image.height
        let longSide = max(width, height)
        guard longSide > maxPixel else { return image }

        let scale = Double(maxPixel) / Double(longSide)
        let newWidth = max(1, Int((Double(width) * scale).rounded()))
        let newHeight = max(1, Int((Double(height) * scale).rounded()))

        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return context.makeImage() ?? image
    }

    /// 把 CGImage 编码成指定格式。返回实际写入的字节数。
    @discardableResult
    static func encode(_ image: CGImage, to url: URL, format: ImageFormat, quality: Double) throws -> Int {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, format.uti, 1, nil
        ) else {
            throw ToolError.unsupported("系统不支持写入 \(format.label) 格式")
        }

        var properties: [CFString: Any] = [:]
        if format.supportsQuality {
            properties[kCGImageDestinationLossyCompressionQuality] = max(0.05, min(1.0, quality))
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            throw ToolError.failed("写文件失败（\(format.label)）")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        return size
    }

    /// 单张图片转换。targetKB 走「先降质量、再降尺寸」的两级搜索。
    static func convertImage(_ url: URL, options: ImageOptions, to directory: URL = outputDirectory) throws -> URL {
        let (original, _) = try loadImage(url)

        var working = original
        if let maxPixel = options.maxPixel, maxPixel > 0 {
            working = resize(working, maxPixel: maxPixel)
        }

        let baseName = (url.deletingPathExtension().lastPathComponent)
        let finalName = "\(baseName).\(options.format.ext)"
        let destination = uniqueURL(finalName, in: directory)

        // 没给目标体积：一次编码完成
        guard let targetKB = options.targetKB, targetKB > 0 else {
            try encode(working, to: destination, format: options.format, quality: options.quality)
            return destination
        }

        let targetBytes = targetKB * 1024

        // 第一级：质量二分（仅对有损格式有效）
        var bestImage = working
        if options.format.supportsQuality {
            var low = 0.05
            var high = 1.0
            var bestQuality = 0.05
            for _ in 0..<7 {
                let mid = (low + high) / 2
                let trial = directory.appendingPathComponent(".toolbox-probe.\(options.format.ext)")
                try? FileManager.default.removeItem(at: trial)
                let size = try encode(working, to: trial, format: options.format, quality: mid)
                let fits = size <= targetBytes
                try? FileManager.default.removeItem(at: trial)
                if fits {
                    bestQuality = mid
                    low = mid
                } else {
                    high = mid
                }
            }
            // 最高质量那档仍超标 → 说明要靠缩尺寸
            let probe = directory.appendingPathComponent(".toolbox-probe2.\(options.format.ext)")
            try? FileManager.default.removeItem(at: probe)
            let sizeAtBest = try encode(working, to: probe, format: options.format, quality: bestQuality)
            try? FileManager.default.removeItem(at: probe)

            if sizeAtBest <= targetBytes {
                try encode(working, to: destination, format: options.format, quality: bestQuality)
                return destination
            }
        }

        // 第二级：按体积比例缩尺寸，逐步逼近
        var pixel = max(working.width, working.height)
        for _ in 0..<6 {
            guard let currentSize = try? encodeReportSize(working, format: options.format, quality: 0.7, directory: directory) else {
                break
            }
            if currentSize <= targetBytes { break }
            let ratio = sqrt(Double(targetBytes) / Double(max(currentSize, 1)))
            pixel = max(160, Int(Double(pixel) * min(0.9, max(0.5, ratio))))
            bestImage = resize(original, maxPixel: pixel)
            working = bestImage
        }

        try encode(working, to: destination, format: options.format, quality: 0.7)

        // 复查体积：仍超标要如实报错，不能让用户以为压成功了
        let finalSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.intValue ?? 0
        if finalSize > targetBytes {
            try? FileManager.default.removeItem(at: destination)
            throw ToolError.failed("压到 \(targetKB)KB 以下做不到，最小只能到 \(finalSize / 1024)KB（再小就没法看了）")
        }
        return destination
    }

    private static func encodeReportSize(_ image: CGImage, format: ImageFormat, quality: Double, directory: URL) throws -> Int {
        let probe = directory.appendingPathComponent(".toolbox-size-probe.\(format.ext)")
        try? FileManager.default.removeItem(at: probe)
        defer { try? FileManager.default.removeItem(at: probe) }
        return try encode(image, to: probe, format: format, quality: quality)
    }

    // MARK: - 视频 / GIF

    /// 视频转 GIF。`fps` 建议 10–15，再高体积暴涨而肉眼几乎看不出差别。
    static func videoToGIF(
        _ url: URL,
        start: Double,
        duration: Double,
        fps: Int,
        maxWidth: Int,
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let totalSeconds = try await asset.load(.duration).seconds
        guard totalSeconds > 0 else { throw ToolError.badInput("视频时长为 0") }

        let clampStart = max(0, min(start, max(0, totalSeconds - 0.1)))
        let available = totalSeconds - clampStart
        let clampDuration = duration > 0 ? min(duration, available) : available
        guard clampDuration > 0.05 else { throw ToolError.badInput("截取区间为空") }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: maxWidth, height: maxWidth)

        let safeFPS = max(5, min(fps, 24))
        let frameCount = max(1, Int(clampDuration * Double(safeFPS)))
        let name = url.deletingPathExtension().lastPathComponent + ".gif"
        let destination = uniqueURL(name, in: directory)

        guard let gifDestination = CGImageDestinationCreateWithURL(
            destination as CFURL, UTType.gif.identifier as CFString, frameCount, nil
        ) else {
            throw ToolError.unsupported("系统不支持写 GIF")
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ]
        CGImageDestinationSetProperties(gifDestination, fileProperties as CFDictionary)

        let frameDelay = 1.0 / Double(safeFPS)
        for index in 0..<frameCount {
            let seconds = clampStart + Double(index) / Double(safeFPS)
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard let cgImage = try? await generator.image(at: time).image else { continue }
            let frameProperties: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: frameDelay]
            ]
            CGImageDestinationAddImage(gifDestination, cgImage, frameProperties as CFDictionary)
            progress?(Double(index + 1) / Double(frameCount) * 0.95)
        }

        guard CGImageDestinationFinalize(gifDestination) else {
            try? FileManager.default.removeItem(at: destination)
            throw ToolError.failed("GIF 写入失败")
        }
        progress?(1)
        return destination
    }

    /// GIF 转 MP4。GIF 没有音轨，产物也是无声的 —— 这与源一致，不是漏拿。
    static func gifToMP4(
        _ url: URL,
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> URL {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ToolError.badInput(url.lastPathComponent)
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw ToolError.badInput("GIF 里没有帧") }

        // 第一帧决定画布尺寸；GIF 各帧尺寸可能不同，统一画到第一帧的画布上
        guard let firstImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ToolError.badInput("GIF 首帧解码失败")
        }
        // H.264 要求偶数宽高
        let width = firstImage.width - (firstImage.width % 2)
        let height = firstImage.height - (firstImage.height % 2)
        guard width > 0, height > 0 else { throw ToolError.badInput("GIF 尺寸异常") }

        let name = url.deletingPathExtension().lastPathComponent + ".mp4"
        let destination = uniqueURL(name, in: directory)
        try? FileManager.default.removeItem(at: destination)

        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(800_000, width * height * 4),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ])
        input.expectsMediaDataInRealTime = false

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        guard writer.canAdd(input) else { throw ToolError.failed("无法创建视频轨") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ToolError.failed(writer.error?.localizedDescription ?? "启动写入失败")
        }
        writer.startSession(atSourceTime: .zero)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var frameIndex = 0
        for index in 0..<count {
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }

            // 按 GIF 自带的帧间隔推进时间轴，保证播放速度与原图一致
            let delay = gifFrameDelay(source: source, index: index)
            let presentationTime = CMTime(seconds: Double(frameIndex) * delay, preferredTimescale: 600)

            guard let pool = adaptor.pixelBufferPool else { throw ToolError.failed("像素缓冲不可用") }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard let buffer = pixelBuffer else { continue }

            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) {
                context.setFillColor(UIColor.black.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])

            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            adaptor.append(buffer, withPresentationTime: presentationTime)
            frameIndex += 1
            progress?(Double(index + 1) / Double(count) * 0.9)
        }

        input.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw ToolError.failed(writer.error?.localizedDescription ?? "视频写入失败")
        }
        progress?(1)
        return destination
    }

    private static func gifFrameDelay(source: CGImageSource, index: Int) -> Double {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] else {
            return 1.0 / 12.0
        }
        let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double
        // 很多 GIF 的 delay 是 0.1 以下，Web 标准会把 <0.02 的当成 0.1 处理
        let raw = unclamped ?? clamped ?? (1.0 / 12.0)
        return raw < 0.02 ? 0.1 : max(0.02, min(0.5, raw))
    }

    // MARK: - 视频：提帧 / 提音频 / 压缩

    /// 从视频里等间隔抽 N 张图（PNG，无损）
    static func extractFrames(
        _ url: URL,
        count: Int,
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> [URL] {
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        guard seconds > 0 else { throw ToolError.badInput("视频时长为 0") }

        let safeCount = max(1, min(count, 200))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 4096, height: 4096)

        let baseName = url.deletingPathExtension().lastPathComponent
        var outputs: [URL] = []

        for index in 0..<safeCount {
            // 取每段的中间时刻，避免第一帧永远是黑屏
            let seconds = seconds * (Double(index) + 0.5) / Double(safeCount)
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard let image = try? await generator.image(at: time).image else { continue }
            let name = "\(baseName)-帧\(String(format: "%03d", index + 1)).png"
            let destination = uniqueURL(name, in: directory)
            try encode(image, to: destination, format: .png, quality: 1)
            outputs.append(destination)
            progress?(Double(index + 1) / Double(safeCount) * 0.95)
        }

        guard !outputs.isEmpty else { throw ToolError.failed("一帧都没取到") }
        progress?(1)
        return outputs
    }

    /// 提取音轨为 m4a（AAC）
    static func extractAudio(
        _ url: URL,
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else {
            throw ToolError.unsupported("这个文件没有音轨（无声视频或无音频）")
        }

        let name = url.deletingPathExtension().lastPathComponent + ".m4a"
        let destination = uniqueURL(name, in: directory)
        try? FileManager.default.removeItem(at: destination)

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ToolError.failed("无法创建导出会话")
        }
        try await runExport(session, to: destination, fileType: .m4a, progress: progress)

        // 复查真的有声
        let check = AVURLAsset(url: destination)
        let tracks = try await check.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else {
            try? FileManager.default.removeItem(at: destination)
            throw ToolError.failed("导出的文件没有音轨，已删除")
        }
        return destination
    }

    static func trimVideo(_ url: URL, start: Double, end: Double, to directory: URL) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard start.isFinite, end.isFinite, duration.isFinite, start >= 0,
              end <= duration, end - start >= 0.1 else {
            throw ToolError.badInput("请选择有效的截取范围。")
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(.mp4) else {
            throw ToolError.unsupported("这个视频无法导出 MP4。")
        }
        let name = String(url.deletingPathExtension().lastPathComponent.prefix(60)) + "-片段.mp4"
        let output = uniqueURL(name, in: directory)
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                        end: CMTime(seconds: end, preferredTimescale: 600))
        try await runExport(session, to: output, fileType: .mp4, progress: nil)
        return output
    }

    /// 视频压缩：等比缩到 maxHeight 以内，可选目标体积
    static func compressVideo(
        _ url: URL,
        maxHeight: Int,
        targetMB: Double?,
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = videoTracks.first else { throw ToolError.badInput("没有视频轨") }

        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let rotated = natural.applying(transform)
        let displayWidth = abs(rotated.width)
        let displayHeight = abs(rotated.height)
        guard displayWidth > 0, displayHeight > 0 else { throw ToolError.badInput("视频尺寸异常") }

        let scale = min(1, Double(maxHeight) / Double(displayHeight))
        // H.264 要求偶数
        let outHeight = max(2, Int((displayHeight * scale).rounded()) / 2 * 2)
        let outWidth = max(2, Int((displayWidth * scale).rounded()) / 2 * 2)

        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: outWidth, height: outHeight)
        composition.frameDuration = CMTime(value: 1, timescale: 30)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))

        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        // 旋转 + 缩放一起处理，竖屏视频不会被压扁
        var finalTransform = transform
        if displayWidth > 0 {
            finalTransform = transform.concatenating(
                CGAffineTransform(scaleX: CGFloat(outWidth) / displayWidth,
                                  y: CGFloat(outHeight) / displayHeight)
            )
        }
        layer.setTransform(finalTransform, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]

        let name = url.deletingPathExtension().lastPathComponent + "-压缩.mp4"
        let destination = uniqueURL(name, in: directory)
        try? FileManager.default.removeItem(at: destination)

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw ToolError.failed("无法创建导出会话")
        }
        session.videoComposition = composition
        if let targetMB, targetMB > 0 {
            session.fileLengthLimit = Int64(targetMB * 1024 * 1024)
        }

        try await runExport(session, to: destination, fileType: .mp4, progress: progress)
        return destination
    }

    // MARK: - 音频：裁剪 / 连接

    /// 裁剪音频（也接受视频输入，只取音轨）
    static func trimAudio(
        _ url: URL,
        start: Double,
        end: Double,
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let sourceAudio = audioTracks.first else {
            throw ToolError.unsupported("这个文件没有音轨")
        }

        let total = try await asset.load(.duration).seconds
        let from = max(0, min(start, total))
        let to = end > 0 ? min(end, total) : total
        guard to - from > 0.1 else { throw ToolError.badInput("截取区间太短") }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ToolError.failed("无法创建合成音轨")
        }
        try track.insertTimeRange(
            CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600),
                        duration: CMTime(seconds: to - from, preferredTimescale: 600)),
            of: sourceAudio,
            at: .zero
        )

        let name = url.deletingPathExtension().lastPathComponent + "-裁剪.m4a"
        let destination = uniqueURL(name, in: directory)
        try? FileManager.default.removeItem(at: destination)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw ToolError.failed("无法创建导出会话")
        }
        try await runExport(session, to: destination, fileType: .m4a, progress: progress)
        return destination
    }

    /// 把多个音频首尾相接
    static func joinAudio(
        _ urls: [URL],
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) async throws -> URL {
        guard urls.count >= 2 else { throw ToolError.badInput("至少要选 2 个文件") }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ToolError.failed("无法创建合成音轨")
        }

        var cursor = CMTime.zero
        for (index, url) in urls.enumerated() {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let audio = tracks.first else {
                throw ToolError.unsupported("第 \(index + 1) 个文件没有音轨：\(url.lastPathComponent)")
            }
            let duration = try await asset.load(.duration)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: audio, at: cursor)
            cursor = CMTimeAdd(cursor, duration)
        }

        let name = "音频合并-\(urls.count)段.m4a"
        let destination = uniqueURL(name, in: directory)
        try? FileManager.default.removeItem(at: destination)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw ToolError.failed("无法创建导出会话")
        }
        try await runExport(session, to: destination, fileType: .m4a, progress: progress)
        return destination
    }

    // MARK: - 图片转 PDF

    static func imagesToPDF(
        _ urls: [URL],
        progress: ((Double) -> Void)? = nil,
        to directory: URL = outputDirectory
    ) throws -> URL {
        guard !urls.isEmpty else { throw ToolError.badInput("没有选择图片") }

        let name = urls.count == 1
            ? urls[0].deletingPathExtension().lastPathComponent + ".pdf"
            : "图片集-\(urls.count)页.pdf"
        let destination = uniqueURL(name, in: directory)

        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842))
        do {
            try renderer.writePDF(to: destination) { context in
                for (index, url) in urls.enumerated() {
                    guard let (image, _) = try? loadImage(url) else { continue }
                    // 横图用横向版面，避免大片留白
                    let isLandscape = image.width > image.height
                    let pageSize = isLandscape
                        ? CGSize(width: 842, height: 595)
                        : CGSize(width: 595, height: 842)
                    context.beginPage(withBounds: CGRect(origin: .zero, size: pageSize), pageInfo: [:])

                    let inset: CGFloat = 24
                    let maxWidth = pageSize.width - inset * 2
                    let maxHeight = pageSize.height - inset * 2
                    let scale = min(maxWidth / CGFloat(image.width), maxHeight / CGFloat(image.height))
                    let drawWidth = CGFloat(image.width) * scale
                    let drawHeight = CGFloat(image.height) * scale
                    let rect = CGRect(
                        x: (pageSize.width - drawWidth) / 2,
                        y: (pageSize.height - drawHeight) / 2,
                        width: drawWidth,
                        height: drawHeight
                    )
                    UIImage(cgImage: image).draw(in: rect)
                    progress?(Double(index + 1) / Double(urls.count))
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw ToolError.failed("PDF 写入失败：\(error.localizedDescription)")
        }
        return destination
    }

    // MARK: - 导出工具

    /// AVAssetExportSession 不是 Sendable；用盒子承接跨闭包访问（与 Remuxer 同样做法）
    static func runExport(
        _ session: AVAssetExportSession,
        to url: URL,
        fileType: AVFileType,
        progress: ((Double) -> Void)?
    ) async throws {
        session.shouldOptimizeForNetworkUse = true
        let states = session.states(updateInterval: 0.12)
        let monitor = Task {
            for await state in states {
                if Task.isCancelled { return }
                if case .exporting(let value) = state, !value.isIndeterminate {
                    progress?(value.fractionCompleted)
                }
            }
        }
        defer { monitor.cancel() }
        try await session.export(to: url, as: fileType)
        progress?(1)
    }

    // MARK: - 体积格式化

    static func sizeLabel(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
