import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LongScreenshotStitcher {
    struct Result: Sendable {
        let url: URL
        let width: Int
        let height: Int
        let usedFrames: Int
        let skippedFrames: Int
        let unmatchedFrames: Int
    }

    private enum StitchError: LocalizedError {
        case notEnoughImages, unreadableImage, differentDimensions, noOverlap(Int)
        case noRecording, recordingTooLong, noScroll, outputTooLarge, exportFailed

        var errorDescription: String? {
            switch self {
            case .notEnoughImages: "至少选择两张有重叠的截图。"
            case .unreadableImage: "有一张截图无法读取。"
            case .differentDimensions: "截图尺寸不一致。请使用同一画面方向和尺寸的截图。"
            case .noOverlap(let index): "第 \(index) 张图接不上。请按滚动顺序选择截图，相邻画面至少保留约四分之一重叠。"
            case .noRecording: "这段录屏无法读取。"
            case .recordingTooLong: "请将录屏剪至两分钟以内再导入。"
            case .noScroll: "没有找到可拼接的滚动。请保持一个方向慢慢滚动，并保留相邻画面的重叠。"
            case .outputTooLarge: "拼接结果太长。请分两次导入或截短录屏。"
            case .exportFailed: "无法生成长截图。"
            }
        }
    }

    private static let canvasWidthLimit = 1_000
    private static let canvasHeightLimit = 28_000
    private static let canvasPixelLimit = 22_000_000

    static func screenshots(
        _ urls: [URL],
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Result {
        guard urls.count >= 2 else { throw StitchError.notEnoughImages }
        let plan = try StitchPlan()
        defer { plan.cleanUp() }
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let image = decodedImage(at: url, longestSide: 2_800) else { throw StitchError.unreadableImage }
                let event = try plan.ingest(image, isRecording: false)
                if event == .unmatched { throw StitchError.noOverlap(index + 1) }
            }
            progress(0.9 * Double(index + 1) / Double(urls.count))
        }
        let result = try plan.render(progress: progress)
        progress(1)
        return result
    }

    static func recording(
        _ url: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Result {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, !videoTracks.isEmpty else { throw StitchError.noRecording }
        guard duration <= 120 else { throw StitchError.recordingTooLong }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: canvasWidthLimit, height: 2_600)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)
        let plan = try StitchPlan()
        defer { plan.cleanUp() }
        let lastTime = max(0, duration - 0.06)
        let samples = min(460, max(2, Int((duration * 7).rounded(.up))))
        for index in 0..<samples {
            try Task.checkCancellation()
            let time = CMTime(seconds: lastTime * Double(index) / Double(samples - 1), preferredTimescale: 600)
            if let sample = try? await generator.image(at: time) {
                try Task.checkCancellation()
                try autoreleasepool { _ = try plan.ingest(sample.image, isRecording: true) }
            }
            progress(0.9 * Double(index + 1) / Double(samples))
        }
        let result = try plan.render(progress: progress)
        progress(1)
        return result
    }

    private static func decodedImage(at url: URL, longestSide: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StitchError.exportFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw StitchError.exportFailed }
    }

    private static func bitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    private final class StitchPlan {
        enum Ingested { case new, duplicate, unmatched }
        enum Direction { case down, up }

        struct Frame {
            let url: URL
            let shift: Int
            let footer: Int
            let startRow: Int
            let storage: Int
        }

        private let directory: URL
        private var width = 0
        private var height = 0
        private var renderedHeight = 0
        private var direction: Direction?
        private var frames: [Frame] = []
        private var previous: Signature?
        private var skipped = 0
        private var unmatched = 0
        private var storedBytes = 0

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("filedeck-stitch-work-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }

        func ingest(_ rawImage: CGImage, isRecording: Bool) throws -> Ingested {
            if width == 0 {
                width = min(canvasWidthLimit, rawImage.width)
                height = Int((Double(rawImage.height) * Double(width) / Double(rawImage.width)).rounded())
                renderedHeight = height
            }
            let newHeight = Int((Double(rawImage.height) * Double(width) / Double(rawImage.width)).rounded())
            guard abs(newHeight - height) <= max(2, height / 75) else { throw StitchError.differentDimensions }
            guard width > 0, height >= 60, height <= canvasHeightLimit, height <= canvasPixelLimit / width else {
                throw StitchError.outputTooLarge
            }
            guard let signature = Signature(image: rawImage, normalizedHeight: height) else { throw StitchError.unreadableImage }
            var shift = 0
            var footer = 0
            if let previous {
                if previous.isDuplicate(of: signature, compressed: isRecording) {
                    skipped += 1
                    return .duplicate
                }
                let fixed = previous.fixedEdges(with: signature)
                let down: Match? = if direction != .up { previous.match(next: signature, edges: fixed, compressed: isRecording) } else { nil }
                let up: Match? = if direction != .down { signature.match(next: previous, edges: fixed, compressed: isRecording) } else { nil }
                if let down, down.error <= (up?.error ?? .infinity) {
                    direction = .down
                    shift = down.shift
                } else if let up {
                    direction = .up
                    shift = up.shift
                } else {
                    unmatched += 1
                    return .unmatched
                }
                renderedHeight += shift
                footer = fixed.bottom
            }
            guard renderedHeight <= canvasHeightLimit, renderedHeight <= canvasPixelLimit / width,
                  frames.count < 460, storedBytes < 300 * 1024 * 1024 else {
                throw StitchError.outputTooLarge
            }
            if direction == .up, let last = frames.last {
                // With an upward recording, only the newest frame can become the top of the result.
                // Now that the next shift is known, the previous full frame can be reduced to its tail.
                let start = storedStart(after: shift)
                if start > 0 {
                    try autoreleasepool {
                        guard let source = CGImageSourceCreateWithURL(last.url as CFURL, nil),
                              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                            throw StitchError.exportFailed
                        }
                        let url = directory.appendingPathComponent("tail-\(frames.count - 1).png")
                        let storage = try persist(image, from: start, at: url)
                        try FileManager.default.removeItem(at: last.url)
                        frames[frames.count - 1] = Frame(url: url, shift: last.shift, footer: last.footer,
                                                       startRow: start, storage: storage)
                        storedBytes += storage - last.storage
                    }
                }
            }
            let url = directory.appendingPathComponent("\(frames.count).png")
            let start = direction == .down ? storedStart(after: shift) : 0
            let normalized = try normalize(rawImage)
            let storage = try persist(normalized, from: start, at: url)
            storedBytes += storage
            frames.append(Frame(url: url, shift: shift, footer: footer, startRow: start, storage: storage))
            self.previous = signature
            return .new
        }

        private func storedStart(after shift: Int) -> Int {
            // Preserve enough rows to account for any fixed footer reported by another pair.
            max(0, height - height / 5 - shift)
        }

        private func normalize(_ image: CGImage) throws -> CGImage {
            if image.width == width, image.height == height { return image }
            guard let canvas = bitmap(width: width, height: height) else { throw StitchError.exportFailed }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(bounds)
            canvas.interpolationQuality = .high
            canvas.draw(image, in: bounds)
            guard let normalized = canvas.makeImage() else { throw StitchError.exportFailed }
            return normalized
        }

        private func persist(_ image: CGImage, from start: Int, at url: URL) throws -> Int {
            if start > 0 {
                guard let tail = image.cropping(to: CGRect(x: 0, y: start, width: width, height: height - start)) else {
                    throw StitchError.exportFailed
                }
                try writePNG(tail, to: url)
            } else {
                try writePNG(image, to: url)
            }
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }

        func render(progress: @Sendable (Double) -> Void) throws -> Result {
            try Task.checkCancellation()
            guard frames.count >= 2 else { throw StitchError.noScroll }
            // Retain the first status/header, append only newly exposed rows, then add the final footer.
            // Most transitions agree on the footer; variation from page whitespace must not cut into it.
            let footers = frames.dropFirst().map(\.footer).sorted()
            let bottom = height - footers[footers.count / 2]
            guard let canvas = bitmap(width: width, height: renderedHeight) else { throw StitchError.exportFailed }
            let indices = direction == .up ? Array(frames.indices.reversed()) : Array(frames.indices)
            var cursor = 0
            for (order, index) in indices.enumerated() {
                try Task.checkCancellation()
                let frame = frames[index]
                let length = if order == 0 { bottom } else { direction == .up ? frames[index + 1].shift : frame.shift }
                let start = order == 0 ? 0 : bottom - length
                let end = order == indices.count - 1 ? height : start + length
                try autoreleasepool {
                    guard let source = CGImageSourceCreateWithURL(frame.url as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                          let part = image.cropping(to: CGRect(x: 0, y: start - frame.startRow, width: width, height: end - start))
                    else { throw StitchError.exportFailed }
                    let drawnHeight = end - start
                    canvas.draw(part, in: CGRect(x: 0, y: renderedHeight - cursor - drawnHeight, width: width, height: drawnHeight))
                    cursor += drawnHeight
                }
                progress(0.9 + 0.08 * Double(order + 1) / Double(frames.count))
            }
            guard cursor == renderedHeight, let image = canvas.makeImage() else { throw StitchError.exportFailed }
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("filedeck-long-screenshot-\(UUID().uuidString).png")
            do {
                try writePNG(image, to: output)
                try Task.checkCancellation()
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            return Result(url: output, width: width, height: renderedHeight,
                          usedFrames: frames.count, skippedFrames: skipped, unmatchedFrames: unmatched)
        }
    }

    private struct Match {
        let shift: Int
        let error: Double
    }

    private struct Signature {
        static let columns = 48

        struct Edges {
            let top: Int
            let bottom: Int
        }

        let height: Int
        let full: [UInt8]
        let blurred: [UInt8]
        let detail: [Int]

        init?(image: CGImage, normalizedHeight: Int) {
            let columns = Self.columns
            let height = normalizedHeight
            var full = [UInt8](repeating: 255, count: columns * height)
            let drawn = full.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: columns, height: height, bitsPerComponent: 8,
                                              bytesPerRow: columns, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: columns, height: height))
                context.interpolationQuality = .medium
                // The scrollbar and edge gestures are not part of the moving content.
                context.draw(image, in: CGRect(x: -2, y: 0, width: columns + 5, height: height))
                return true
            }
            guard drawn else { return nil }
            var blurred = full
            var detail = [Int](repeating: 0, count: height)
            // Keep source rows for exact fitting and a vertical blur for the coarse search.
            for y in 0..<height {
                var darkest = 255
                var lightest = 0
                var variation = 0
                let center = y * columns
                let nearTop = max(0, y - 2) * columns
                let top = max(0, y - 4) * columns
                let nearBottom = min(height - 1, y + 2) * columns
                let bottom = min(height - 1, y + 4) * columns
                for x in 0..<columns {
                    let a = Int(full[top + x])
                    let b = Int(full[nearTop + x])
                    let c = Int(full[center + x])
                    let d = Int(full[nearBottom + x])
                    let e = Int(full[bottom + x])
                    blurred[center + x] = UInt8((a + 2 * b + 2 * c + 2 * d + e) / 8)
                    darkest = min(darkest, c)
                    lightest = max(lightest, c)
                    variation += abs(b - d)
                }
                detail[y] = lightest - darkest + 3 * variation / columns
            }
            self.height = height
            self.full = full
            self.blurred = blurred
            self.detail = detail
        }

        func isDuplicate(of other: Signature, compressed: Bool) -> Bool {
            let start = height / 12
            let end = height - start
            let limit = compressed ? 1.8 : 0.28
            var total = 0
            var count = 0
            var meaningful = 0
            for row in stride(from: start, to: end, by: max(1, height / 120)) {
                let error = Self.rowError(full, row, other.full, row, columnStep: 2)
                total += error
                count += 1
                if error > (compressed ? 70 : 24) { meaningful += 1 }
            }
            return count > 0 && Double(total) / Double(count * (Self.columns / 2)) <= limit && meaningful <= count / 40
        }

        func fixedEdges(with other: Signature) -> Edges {
            let cap = height / 5
            func fixedExtent(fromBottom: Bool) -> Int {
                var lastMatch = 0
                for distance in stride(from: 1, through: cap, by: 2) {
                    let row = fromBottom ? height - distance : distance - 1
                    let close = Self.rowError(full, row, other.full, row, columnStep: 2) < 63
                    if close { lastMatch = distance }
                    if distance - lastMatch > max(5, height / 130) { break }
                }
                return lastMatch > 5 ? lastMatch : 0
            }
            return Edges(top: fixedExtent(fromBottom: false), bottom: fixedExtent(fromBottom: true))
        }

        func match(next: Signature, edges: Edges, compressed: Bool) -> Match? {
            let margin = max(3, height / 100)
            let start = min(height / 5, edges.top) + margin
            let end = height - min(height / 5, edges.bottom) - margin
            let minimumOverlap = max(42, height / 5)
            let maximumShift = end - start - minimumOverlap
            guard maximumShift >= 3 else { return nil }

            func error(at shift: Int, coarse: Bool) -> Double {
                let rows = coarse ? 22 : 66
                let upper = end - shift
                let a = coarse ? blurred : full
                let b = coarse ? next.blurred : next.full
                let columnStep = coarse ? 4 : 2
                var total = 0
                var weights = 0
                var textured = 0
                for slot in 0..<rows {
                    let row = start + (2 * slot + 1) * (upper - start) / (2 * rows)
                    let texture = max(detail[row + shift], next.detail[row])
                    let weight = 5 + min(80, texture)
                    total += weight * Self.rowError(a, row + shift, b, row, columnStep: columnStep)
                    weights += weight
                    if texture >= 12 { textured += 1 }
                }
                guard textured >= max(3, rows / 9) else { return .infinity }
                return Double(total) / Double(weights * (Self.columns / columnStep))
            }

            let stationary = error(at: 0, coarse: false)
            var rough: [Match] = []
            for shift in stride(from: 3, through: maximumShift, by: 5) {
                let score = error(at: shift, coarse: true)
                if score.isFinite { rough.append(Match(shift: shift, error: score)) }
            }
            rough.sort { $0.error < $1.error }
            var seeds: [Int] = []
            for candidate in rough {
                if seeds.contains(where: { abs($0 - candidate.shift) < 6 }) { continue }
                seeds.append(candidate.shift)
                if seeds.count == 9 { break }
            }
            var offsets = Set<Int>()
            var refined: [Match] = []
            for seed in seeds {
                for shift in max(3, seed - 5)...min(maximumShift, seed + 5) where offsets.insert(shift).inserted {
                    let score = error(at: shift, coarse: false)
                    if score.isFinite { refined.append(Match(shift: shift, error: score)) }
                }
            }
            guard let best = refined.min(by: { $0.error < $1.error }),
                  best.error <= (compressed ? 13.0 : 8.0),
                  best.error < stationary * 0.66 || best.error < 0.7
            else { return nil }
            if let competing = refined.filter({ abs($0.shift - best.shift) > 8 }).min(by: { $0.error < $1.error }),
               competing.error < best.error * 1.04 + 0.22 {
                return nil
            }
            return best
        }

        private static func rowError(_ first: [UInt8], _ row: Int, _ second: [UInt8], _ otherRow: Int, columnStep: Int) -> Int {
            let a = row * columns
            let b = otherRow * columns
            var difference = 0
            for x in stride(from: 0, to: columns, by: columnStep) {
                difference += abs(Int(first[a + x]) - Int(second[b + x]))
            }
            return difference
        }
    }
}
