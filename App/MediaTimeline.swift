import SwiftUI
import AVFoundation
import ImageIO
import UIKit

struct GIFFrames {
    private let source: CGImageSource
    let timing: Timing

    struct Timing: Sendable {
        let ends: [Double]
        var duration: Double { ends.last ?? 0 }

        func index(at seconds: Double) -> Int {
            var low = 0
            var high = max(0, ends.count - 1)
            while low < high {
                let middle = (low + high) / 2
                if seconds < ends[middle] { high = middle } else { low = middle + 1 }
            }
            return low
        }
    }

    init?(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        self.source = source
        var current = 0.0
        let ends = (0..<CGImageSourceGetCount(source)).map { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            current += delay.isFinite && delay >= 0.02 ? delay : 0.1
            return current
        }
        timing = Timing(ends: ends)
    }

    func image(_ index: Int, maxPixel: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

enum MediaScrubPhase {
    case began, ended, cancelled
}

struct MediaFilmstrip: View {
    var url: URL?
    @Binding var position: Double
    let duration: Double
    var selection: ClosedRange<Double>? = nil
    var onScrubbing: (MediaScrubPhase) -> Void = { _ in }

    @State private var thumbnails: [UIImage?] = []
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let preview = thumbnails.contains { $0 != nil }
            let head = min(max(1, width * min(max(position, 0), 1)), max(1, width - 2))
            ZStack(alignment: .leading) {
                if preview {
                    GeometryReader { strip in
                        HStack(spacing: 0) {
                            ForEach(thumbnails.indices, id: \.self) { index in
                                GeometryReader { tile in
                                    if let image = thumbnails[index] {
                                        Image(uiImage: image).resizable().scaledToFill()
                                            .frame(width: tile.size.width, height: tile.size.height)
                                            .clipped()
                                    } else {
                                        Theme.card
                                    }
                                }
                            }
                        }
                        .frame(width: strip.size.width, height: strip.size.height)
                    }
                    .frame(height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.14))
                    }
                } else {
                    // Keep the same scrubber where a stream or codec cannot provide thumbnails.
                    Capsule().fill(Theme.card).frame(height: 4)
                    Capsule().fill(Theme.accent.opacity(0.50)).frame(width: head, height: 4)
                }
                if let selection {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Theme.accent, lineWidth: 1.5)
                        .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                        .frame(width: max(2, width * (selection.upperBound - selection.lowerBound)), height: preview ? 38 : 10)
                        .offset(x: width * selection.lowerBound)
                }
                Capsule()
                    .fill(Theme.accentSolid)
                    .frame(width: 2, height: preview ? 44 : 16)
                    .shadow(color: .black.opacity(0.55), radius: 2)
                    .offset(x: head - 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay { FilmstripInput(handle: handleInput).accessibilityHidden(true) }
        }
        .frame(height: 48)
        .allowsHitTesting(duration > 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放位置")
        .accessibilityValue("\(mediaTime(position * duration)) / \(mediaTime(duration))")
        .accessibilityIdentifier("media-filmstrip")
        .accessibilityAdjustableAction { direction in
            guard duration > 0 else { return }
            let delta = min(5 / duration, 0.1)
            onScrubbing(.began)
            position = min(1, max(0, position + (direction == .increment ? delta : -delta)))
            onScrubbing(.ended)
        }
        .task(id: url) {
            thumbnails = []
            guard let url, url.isFileURL else { return }
            let frames = await Self.thumbnails(for: url)
            guard !Task.isCancelled else { return }
            thumbnails = frames
        }
    }

    private func handleInput(_ event: FilmstripInput.Event) {
        guard duration > 0 else { return }
        switch event {
        case .began(let fraction):
            dragStart = position
            onScrubbing(.began)
            position = fraction
        case .changed(let fraction):
            if dragStart != nil { position = fraction }
        case .ended(let fraction):
            guard dragStart != nil else { return }
            position = fraction
            dragStart = nil
            onScrubbing(.ended)
        case .cancelled:
            guard let start = dragStart else { return }
            dragStart = nil
            position = start
            onScrubbing(.cancelled)
        case .tap(let fraction):
            onScrubbing(.began)
            position = fraction
            onScrubbing(.ended)
        }
    }

    private static func thumbnails(for url: URL) async -> [UIImage?] {
        if url.pathExtension.lowercased() == "gif" {
            return await Task.detached(priority: .utility) {
                guard let gif = GIFFrames(url) else { return [] }
                return (0..<8).map { index in
                    gif.image(gif.timing.index(at: gif.timing.duration * Double(index) / 8), maxPixel: 140)
                }
            }.value
        }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 170, height: 104)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        var images: [UIImage?] = []
        for index in 0..<8 {
            guard !Task.isCancelled else { return [] }
            let time = CMTime(seconds: duration * Double(index) / 8, preferredTimescale: 600)
            let frame = try? await generator.image(at: time)
            images.append(frame.map { UIImage(cgImage: $0.image) })
        }
        return images
    }
}

/// Timeline touches stay inside the strip. A vertical pan can scroll the surrounding tool form.
private struct FilmstripInput: UIViewRepresentable {
    enum Event {
        case began(Double), changed(Double), ended(Double), cancelled, tap(Double)
    }

    let handle: (Event) -> Void

    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) { view.handle = handle }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var handle: ((Event) -> Void)?

        init() {
            super.init(frame: .zero)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            let tap = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
            tap.require(toFail: pan)
            addGestureRecognizer(pan)
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { return nil }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let delta = pan.translation(in: self)
            return abs(delta.x) >= abs(delta.y)
        }

        @objc private func drag(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began: handle?(.began(fraction(for: gesture)))
            case .changed: handle?(.changed(fraction(for: gesture)))
            case .ended: handle?(.ended(fraction(for: gesture)))
            case .cancelled: handle?(.cancelled)
            default: break
            }
        }

        @objc private func tap(_ gesture: UITapGestureRecognizer) {
            handle?(.tap(fraction(for: gesture)))
        }

        private func fraction(for gesture: UIGestureRecognizer) -> Double {
            max(0, min(1, gesture.location(in: self).x / max(1, bounds.width)))
        }
    }
}

func mediaTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max / 100) else { return "--:--" }
    let whole = Int(seconds)
    let minutes = whole / 60
    if minutes >= 60 { return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, whole % 60) }
    if seconds < 60 { return String(format: "0:%04.1f", min(seconds, 59.9)) }
    return String(format: "%d:%02d", minutes, whole % 60)
}

struct ToolVideoPreview: View {
    let url: URL
    var from: Double? = nil
    var to: Double? = nil
    var setPoint: ((Bool, Double, Double) -> Void)? = nil

    @State private var duration = 0.0
    @State private var position = 0.0
    @State private var frame: UIImage?
    @State private var generator: AVAssetImageGenerator?
    @State private var previewUnavailable = false

    private var range: ClosedRange<Double>? {
        guard let from, let to, duration > 0 else { return nil }
        let start = min(1, max(0, from / duration))
        let end = min(1, max(start, to / duration))
        return start...end
    }

    var body: some View {
        VStack(spacing: 7) {
            if let frame {
                Image(uiImage: frame)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(height: 152)
                    .background(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .accessibilityLabel("当前视频画面")
            } else if previewUnavailable {
                Text("此文件无法生成缩略帧")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 55, alignment: .leading)
            }
            if duration > 0 {
                MediaFilmstrip(url: url, position: $position, duration: duration, selection: range)
                HStack {
                    Text(mediaTime(position * duration))
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    Text(mediaTime(duration))
                        .foregroundStyle(Theme.textSecondary)
                }
                .font(.caption.monospacedDigit())

                if let setPoint {
                    HStack(spacing: 8) {
                        Button("设为起点") { setPoint(false, position * duration, duration) }
                        Button("设为终点") { setPoint(true, position * duration, duration) }
                    }
                    .buttonStyle(FlowButtonStyle())
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task(id: url) {
            position = 0
            duration = 0
            frame = nil
            generator = nil
            previewUnavailable = false
            let asset = AVURLAsset(url: url)
            guard let seconds = try? await asset.load(.duration).seconds,
                  seconds.isFinite, seconds > 0 else {
                if !Task.isCancelled { previewUnavailable = true }
                return
            }
            guard !Task.isCancelled else { return }
            duration = seconds
            if let video = try? await asset.loadTracks(withMediaType: .video), !video.isEmpty {
                let decoder = AVAssetImageGenerator(asset: asset)
                decoder.appliesPreferredTrackTransform = true
                decoder.maximumSize = CGSize(width: 600, height: 480)
                generator = decoder
            }
        }
        .task(id: FrameRequest(position: position, ready: generator != nil)) {
            guard let generator, duration > 0 else { return }
            let time = CMTime(seconds: min(duration * position, max(0, duration - 0.02)), preferredTimescale: 600)
            if position > 0 { try? await Task.sleep(for: .milliseconds(28)) }
            guard !Task.isCancelled else { return }
            let result = try? await generator.image(at: time)
            guard !Task.isCancelled else { return }
            if let result { frame = UIImage(cgImage: result.image) }
        }
    }

    private struct FrameRequest: Equatable {
        let position: Double
        let ready: Bool
    }
}

struct GIFFilePreview: View {
    let url: URL
    var height: CGFloat? = nil

    @State private var decoder: GIFPreviewDecoder?
    @State private var frame: UIImage?
    @State private var position = 0.0
    @State private var playing = false
    @State private var scrubbing = false
    @State private var seekRevision = 0
    @State private var loadFinished = false

    private var duration: Double { decoder?.timing.duration ?? 0 }
    private var frameIndex: Int { decoder?.timing.index(at: position * duration) ?? 0 }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Color.black
                if let frame {
                    Image(uiImage: frame).resizable().scaledToFit()
                        .accessibilityLabel("GIF 当前画面")
                } else if loadFinished {
                    Text("无法预览此 GIF").font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(height: height)
            .frame(minHeight: 130)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            if let timing = decoder?.timing {
                MediaFilmstrip(url: url, position: $position, duration: duration) { phase in
                    switch phase {
                    case .began:
                        scrubbing = true
                    case .ended, .cancelled:
                        scrubbing = false
                        seekRevision += 1
                    }
                }
                HStack {
                    Button {
                        playing.toggle()
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(playing ? "暂停 GIF" : "播放 GIF")
                    Spacer()
                    Text("第 \(frameIndex + 1) / \(timing.ends.count) 帧")
                    Spacer()
                    Text(mediaTime(duration))
                }
                .font(.footnote.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(height == nil ? 16 : 0)
        .background(Theme.pageBackground)
        .task(id: url) {
            decoder = nil
            position = 0
            frame = nil
            playing = false
            loadFinished = false
            let loaded = await GIFPreviewDecoder.open(url)
            guard !Task.isCancelled else { return }
            decoder = loaded
            loadFinished = true
        }
        .task(id: FrameRequest(url: url, index: frameIndex, isReady: decoder != nil)) {
            guard let decoded = await decoder?.image(frameIndex), !Task.isCancelled else { return }
            frame = decoded
        }
        .task(id: PlaybackRequest(isPlaying: playing && !scrubbing, seekRevision: seekRevision)) {
            guard playing, !scrubbing, let timing = decoder?.timing else { return }
            let start = position * timing.duration
            let clock = ContinuousClock()
            let began = clock.now
            while !Task.isCancelled && playing && !scrubbing {
                let elapsed = began.duration(to: clock.now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
                let time = (start + seconds).truncatingRemainder(dividingBy: timing.duration)
                position = time / timing.duration
                let delay = max(0.02, timing.ends[timing.index(at: time)] - time)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private struct FrameRequest: Equatable {
        let url: URL
        let index: Int
        let isReady: Bool
    }

    private struct PlaybackRequest: Equatable {
        let isPlaying: Bool
        let seekRevision: Int
    }
}

private actor GIFPreviewDecoder {
    nonisolated let timing: GIFFrames.Timing
    private let frames: GIFFrames

    private init(_ frames: GIFFrames) {
        self.frames = frames
        timing = frames.timing
    }

    static func open(_ url: URL) async -> GIFPreviewDecoder? {
        GIFFrames(url).map { GIFPreviewDecoder($0) }
    }

    func image(_ index: Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        return frames.image(index, maxPixel: 800)
    }
}
