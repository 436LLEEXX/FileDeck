import AVFoundation
import ImageIO
import SwiftUI

struct WatermarkEditor: View {
    let url: URL
    let video: Bool
    @Binding var areas: [WatermarkArea]

    @State private var frame: UIImage?
    @State private var duration = 0.0
    @State private var position = 0.0
    @State private var error: String?
    @State private var showsFullscreen = false
    @State private var savedAreas: [WatermarkArea] = []
    @State private var savedPosition = 0.0
    @State private var loadedPosition: Double?
    @State private var isDragging = false

    private var frameReady: Bool { !video || loadedPosition == position }

    private var currentArea: CGRect? { WatermarkArea.rect(at: position, areas: areas) }
    private var currentKeyframe: WatermarkArea? { areas.first { abs($0.time - position) < 0.025 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let frame {
                HStack {
                    Text("框选水印").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if video {
                        Button("全屏选区", systemImage: "arrow.up.left.and.arrow.down.right") {
                            savedAreas = areas
                            savedPosition = position
                            showsFullscreen = true
                        }
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("watermark-fullscreen")
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { selectionActions }
                    VStack(alignment: .leading, spacing: 10) { selectionActions }
                }
                .font(.footnote)
                canvas(frame)
                    .frame(height: min(285, max(165, 320 * frame.size.height / frame.size.width)))
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: 10))
                    .clipped()
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Theme.warning)
                }
                timeline()
                Text(video ? "水印移动时，拖到新位置出现的时间，再框选一次。相邻关键帧之间会自动过渡。"
                           : "在预览上拖出矩形，尽量贴合水印边缘。")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            } else if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Theme.warning)
            } else {
                ProgressView("正在读取预览").frame(maxWidth: .infinity, minHeight: 90)
            }
        }
        .fullScreenCover(isPresented: $showsFullscreen) { fullscreen }
        .task(id: url) {
            frame = nil
            loadedPosition = nil
            error = nil
            position = 0
            duration = 0
            if video {
                if let length = try? await AVURLAsset(url: url).load(.duration).seconds, length.isFinite, length > 0 {
                    duration = max(0, length - 0.05)
                }
            } else {
                let source = CGImageSourceCreateWithURL(url as CFURL, nil)
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 800] as [CFString: Any]
                if let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    frame = UIImage(cgImage: image)
                } else {
                    error = "无法读取图片预览"
                }
            }
        }
        .task(id: PreviewFrame(url: url, time: position)) {
            guard video else { return }
            let time = position
            do {
                try await Task.sleep(for: .milliseconds(65))
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 1920, height: 1920)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
                let result = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
                try Task.checkCancellation()
                frame = UIImage(cgImage: result.image)
                loadedPosition = time
                error = nil
            } catch {
                if !Task.isCancelled { self.error = "无法读取该视频画面" }
            }
        }
    }

    @ViewBuilder
    private var selectionActions: some View {
        Menu {
            Button("左上角") { mark(CGRect(x: 0.02, y: 0.02, width: 0.24, height: 0.11)) }
            Button("右上角") { mark(CGRect(x: 0.74, y: 0.02, width: 0.24, height: 0.11)) }
            Button("左下角") { mark(CGRect(x: 0.02, y: 0.87, width: 0.24, height: 0.11)) }
            Button("右下角") { mark(CGRect(x: 0.74, y: 0.87, width: 0.24, height: 0.11)) }
        } label: {
            Label("常用位置", systemImage: "chevron.down")
                .labelStyle(.titleAndIcon)
                .padding(.trailing, 6)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        if video, let currentKeyframe, areas.count > 1 {
            Button("移除本帧选区") { areas.removeAll { $0.id == currentKeyframe.id } }
                .frame(minHeight: 44)
        }
        if !areas.isEmpty {
            Button("清除选区") { areas.removeAll() }.frame(minHeight: 44)
        }
    }

    private var fullscreen: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("取消") {
                    areas = savedAreas
                    position = savedPosition
                    showsFullscreen = false
                }
                .frame(minWidth: 49, minHeight: 44)
                Spacer()
                Text("水印选区").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("完成") { showsFullscreen = false }
                    .fontWeight(.semibold)
                    .frame(minWidth: 49, minHeight: 44)
                    .accessibilityIdentifier("watermark-fullscreen-done")
            }
            .padding(.horizontal, 16)
            if let frame {
                canvas(frame, fullscreen: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            VStack(alignment: .leading, spacing: 4) {
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(Theme.warning)
                }
                if duration > 0 { timeline(compact: true) }
            }
            .font(.footnote)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .background(Theme.pageBackground.ignoresSafeArea())
        .interactiveDismissDisabled()
    }

    private func canvas(_ frame: UIImage, fullscreen: Bool = false) -> some View {
        WatermarkCanvas(image: frame, rect: currentArea, fullscreen: fullscreen, ready: frameReady,
                        onDrag: { isDragging = $0 }, commit: mark)
    }

    @ViewBuilder
    private func timeline(compact: Bool = false) -> some View {
        if video, duration > 0 {
            Slider(value: $position, in: 0...duration) { Text("选择视频帧") }
                .accessibilityIdentifier("watermark-timeline")
                .disabled(isDragging)
            HStack {
                Text("\(position, format: .number.precision(.fractionLength(1))) 秒").monospacedDigit()
                Spacer()
                Text("\(areas.count) 个关键帧").accessibilityIdentifier("watermark-keyframe-count")
            }
            .font(.caption).foregroundStyle(Theme.textSecondary)
            if !compact && !areas.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(areas) { key in
                            FlowFilterChip(title: key.time.formatted(.number.precision(.fractionLength(1))) + "s",
                                           selected: currentKeyframe?.id == key.id) { position = key.time }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func mark(_ rect: CGRect) {
        guard frameReady else { return }
        let time = video ? (currentKeyframe?.time ?? position) : 0
        areas.removeAll { abs($0.time - time) < 0.001 }
        areas.append(WatermarkArea(time: time, rect: rect))
        areas.sort { $0.time < $1.time }
    }

    private struct PreviewFrame: Equatable {
        let url: URL
        let time: Double
    }
}

private struct WatermarkCanvas: View {
    let image: UIImage
    let rect: CGRect?
    let fullscreen: Bool
    let ready: Bool
    let onDrag: (Bool) -> Void
    let commit: (CGRect) -> Void

    @State private var zoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var panStart: CGSize?
    @State private var panning = false
    @State private var draft: CGRect?
    @State private var edit: Edit?
    @GestureState private var dragActive = false

    private enum Edit {
        case draw(CGPoint)
        case move(CGRect, CGPoint)
        case corner(CGPoint)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let bounds = CGRect(origin: .zero, size: geometry.size)
                let fitted = AVMakeRect(aspectRatio: image.size, insideRect: bounds.insetBy(dx: fullscreen ? 13 : 0, dy: fullscreen ? 12 : 0))
                let translation = clamped(offset, for: zoom, fitted: fitted, in: bounds)
                let media = CGRect(x: fitted.midX + translation.width - fitted.width * zoom / 2,
                                   y: fitted.midY + translation.height - fitted.height * zoom / 2,
                                   width: fitted.width * zoom, height: fitted.height * zoom)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: image).resizable()
                        .frame(width: media.width, height: media.height)
                        .position(x: media.midX, y: media.midY)
                    if let box = draft ?? rect, ready {
                        selection(box, in: media)
                    }
                    if !ready {
                        ProgressView().tint(.white).position(x: bounds.midX, y: bounds.midY)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: bounds.width, height: bounds.height)
                .background(fullscreen ? Color.black : Theme.field)
                .contentShape(Rectangle())
                .gesture(drag(in: media, fitted: fitted, bounds: bounds))
                .clipped()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("水印选区画布")
                .accessibilityValue(rect.map { box in
                    "左 \(Int(box.minX * 100))%，上 \(Int(box.minY * 100))%，宽 \(Int(box.width * 100))%，高 \(Int(box.height * 100))%"
                } ?? "未选择")
                .accessibilityIdentifier(fullscreen ? "watermark-fullscreen-canvas" : "watermark-canvas")
                .onChange(of: geometry.size) { _, _ in
                    offset = clamped(offset, for: zoom, fitted: fitted, in: bounds)
                }
            }
            if fullscreen {
                HStack {
                    Button {
                        panning.toggle()
                    } label: {
                        Label(panning ? "返回框选" : "移动画面", systemImage: panning ? "viewfinder" : "hand.draw")
                    }
                    .frame(minHeight: 44)
                    .disabled(zoom == 1)
                    .accessibilityIdentifier("watermark-pan")
                    Spacer()
                    Button(zoom == 1 ? "放大 2×" : "适合屏幕", systemImage: zoom == 1 ? "plus.magnifyingglass" : "arrow.down.right.and.arrow.up.left") {
                        zoom = zoom == 1 ? 2 : 1
                        if zoom == 1 {
                            offset = .zero
                            panning = false
                        }
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("watermark-zoom")
                }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 16)
                Text(panning ? "拖动画面查看边角" : "拖出选区，拖动四角可微调")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 4)
            }
        }
        .onChange(of: dragActive) { _, active in
            if !active {
                edit = nil
                draft = nil
                panStart = nil
                onDrag(false)
            }
        }
    }

    private func selection(_ box: CGRect, in media: CGRect) -> some View {
        let width = box.width * media.width
        let height = box.height * media.height
        return ZStack {
            Rectangle().fill(Theme.accent.opacity(0.18))
                .overlay { Rectangle().strokeBorder(Theme.accent, lineWidth: 1.5) }
            if fullscreen {
                ForEach(0..<4) { corner in
                    Circle().fill(Theme.textPrimary)
                        .overlay { Circle().strokeBorder(Theme.accent, lineWidth: 2) }
                        .frame(width: 10, height: 10)
                        .position(x: corner.isMultiple(of: 2) ? 0 : width, y: corner < 2 ? 0 : height)
                }
            }
        }
        .frame(width: width, height: height)
        .position(x: media.minX + box.midX * media.width, y: media.minY + box.midY * media.height)
        .allowsHitTesting(false)
    }

    private func drag(in media: CGRect, fitted: CGRect, bounds: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($dragActive) { _, active, _ in active = true }
            .onChanged { value in
                guard ready, media.width > 0, media.height > 0 else { return }
                if panning {
                    let start = panStart ?? offset
                    panStart = start
                    offset = clamped(CGSize(width: start.width + value.translation.width,
                                            height: start.height + value.translation.height),
                                     for: zoom, fitted: fitted, in: bounds)
                    return
                }
                if edit == nil {
                    guard media.insetBy(dx: -14, dy: -14).contains(value.startLocation) else { return }
                    edit = begin(value.startLocation, in: media)
                    onDrag(true)
                }
                draft = editedRect(towards: unit(value.location, in: media))
            }
            .onEnded { value in
                if ready, !panning, let box = editedRect(towards: unit(value.location, in: media)),
                   box.width >= 0.004, box.height >= 0.004, box.width * box.height < 0.98 {
                    commit(box)
                }
                edit = nil
                draft = nil
                panStart = nil
                onDrag(false)
            }
    }

    private func begin(_ point: CGPoint, in media: CGRect) -> Edit {
        let start = unit(point, in: media)
        guard fullscreen, let rect else { return .draw(start) }
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
        func distance(_ corner: CGPoint) -> CGFloat {
            hypot(point.x - media.minX - corner.x * media.width, point.y - media.minY - corner.y * media.height)
        }
        if let index = corners.indices.min(by: { distance(corners[$0]) < distance(corners[$1]) }),
           distance(corners[index]) <= 22 {
            return .corner(corners[3 - index])
        }
        return rect.contains(start) ? .move(rect, start) : .draw(start)
    }

    private func editedRect(towards point: CGPoint) -> CGRect? {
        switch edit {
        case .draw(let anchor), .corner(let anchor):
            return CGRect(x: min(anchor.x, point.x), y: min(anchor.y, point.y),
                          width: abs(anchor.x - point.x), height: abs(anchor.y - point.y))
        case .move(let box, let start):
            return CGRect(x: min(1 - box.width, max(0, box.minX + point.x - start.x)),
                          y: min(1 - box.height, max(0, box.minY + point.y - start.y)),
                          width: box.width, height: box.height)
        case nil:
            return nil
        }
    }

    private func unit(_ point: CGPoint, in media: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (point.x - media.minX) / media.width)),
                y: min(1, max(0, (point.y - media.minY) / media.height)))
    }

    private func clamped(_ requested: CGSize, for zoom: CGFloat, fitted: CGRect, in bounds: CGRect) -> CGSize {
        guard zoom > 1 else { return .zero }
        let x = max(0, (fitted.width * zoom - bounds.width + 26) / 2)
        let y = max(0, (fitted.height * zoom - bounds.height + 24) / 2)
        return CGSize(width: min(x, max(-x, requested.width)), height: min(y, max(-y, requested.height)))
    }
}

struct WatermarkAPISettingsView: View {
    @State private var draft = ""
    @State private var hasKey = WatermarkAPIKey.read() != nil
    @State private var feedback: String?

    var body: some View {
        Form {
            Section {
                SecureField("fal.ai API 密钥", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("watermark-api-key")
                Button("保存密钥") { persist(draft) }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if hasKey {
                    Button("移除密钥", role: .destructive) { persist("") }
                }
            } header: {
                Text(hasKey ? "已配置密钥" : "尚未配置")
            } footer: {
                Text("密钥保存在本机钥匙串。只有选择 AI 模式并确认时，所选素材和蒙版才会上传到 fal.ai。服务费用由你的 fal.ai 账户支付。")
            }
            .listRowBackground(Theme.card)
            if let feedback { Text(feedback).font(.footnote) }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.pageBackground)
        .navigationTitle("AI 去水印")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func persist(_ value: String) {
        guard WatermarkAPIKey.save(value) else {
            feedback = "无法保存密钥，请检查密钥格式"
            return
        }
        hasKey = !value.isEmpty
        draft = ""
        feedback = hasKey ? "已保存" : "已移除"
    }
}
