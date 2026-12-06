import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import PhotosUI

// MARK: - 工具定义

enum ToolCategory: String, CaseIterable, Identifiable {
    case image = "图片"
    case gif = "GIF / 动图"
    case video = "视频"
    case audio = "音频"
    case pdf = "PDF"
    case archive = "解压 / 压缩"

    var id: String { rawValue }
}

enum ToolKind: String, CaseIterable, Identifiable, Sendable {
    case longScreenshot
    case imageConvert
    case imageCompress
    case imageTargetSize
    case imageWatermark
    case videoToGIF
    case gifToMP4
    case videoFrames
    case videoToMP4
    case videoCompress
    case videoWatermark
    case extractAudio
    case audioTrim
    case audioJoin
    case imageToPDF
    case zipExtract
    case zipCompress

    var id: String { rawValue }

    var category: ToolCategory {
        switch self {
        case .longScreenshot, .imageConvert, .imageCompress, .imageTargetSize, .imageWatermark: return .image
        case .videoToGIF, .gifToMP4: return .gif
        case .videoFrames, .videoToMP4, .videoCompress, .videoWatermark: return .video
        case .extractAudio, .audioTrim, .audioJoin: return .audio
        case .imageToPDF: return .pdf
        case .zipExtract, .zipCompress: return .archive
        }
    }

    var title: String {
        switch self {
        case .longScreenshot: return "长截图"
        case .imageConvert: return "格式转换"
        case .imageCompress: return "压缩 / 缩放"
        case .imageTargetSize: return "压到指定大小"
        case .imageWatermark: return "图片去水印"
        case .videoToGIF: return "视频转 GIF"
        case .gifToMP4: return "GIF 转 MP4"
        case .videoFrames: return "提取照片"
        case .videoToMP4: return "视频转 MP4"
        case .videoCompress: return "压缩视频"
        case .videoWatermark: return "视频去水印"
        case .extractAudio: return "提取音频"
        case .audioTrim: return "裁剪音频"
        case .audioJoin: return "拼接音频"
        case .imageToPDF: return "转 PDF"
        case .zipExtract: return "解压压缩包"
        case .zipCompress: return "打包为压缩包"
        }
    }

    var icon: String {
        switch self {
        case .longScreenshot: return "doc.on.doc"
        case .imageConvert: return "arrow.triangle.2.circlepath"
        case .imageCompress: return "arrow.down.right.and.arrow.up.left"
        case .imageTargetSize: return "arrow.down.to.line"
        case .imageWatermark, .videoWatermark: return "eraser"
        case .videoToGIF: return "play.rectangle"
        case .gifToMP4: return "rectangle.on.rectangle"
        case .videoFrames: return "photo.on.rectangle.angled"
        case .videoToMP4: return "film"
        case .videoCompress: return "arrow.down.right.and.arrow.up.left"
        case .extractAudio: return "waveform"
        case .audioTrim: return "scissors"
        case .audioJoin: return "link"
        case .imageToPDF: return "doc.richtext"
        case .zipExtract: return "archivebox"
        case .zipCompress: return "arrow.down.doc"
        }
    }

    /// 这个工具能不能真做：不能做的一律标出来，不做「点了才发现不行」
    var capabilityNote: String? {
        switch self {
        case .videoToMP4:
            return "支持 iOS 可解码的视频文件，例如 MOV、M4V 和 MP4。"
        case .imageWatermark:
            return "支持静态图片。"
        default:
            return nil
        }
    }

    var acceptedTypes: [UTType] {
        switch self {
        case .longScreenshot: return [.image, .movie, .video]
        case .imageConvert, .imageCompress, .imageTargetSize, .imageWatermark:
            return [.image]
        case .videoToGIF, .videoFrames, .videoToMP4, .videoCompress, .extractAudio, .videoWatermark:
            return [.movie, .video, .mpeg4Movie]
        case .gifToMP4:
            return [.gif]
        case .audioTrim, .audioJoin:
            return [.audio, .movie]
        case .imageToPDF:
            return [.image]
        case .zipExtract:
            return ArchiveTool.contentTypes + [.archive]
        case .zipCompress:
            return [.item, .folder]
        }
    }

    var allowsMultiple: Bool {
        switch self {
        case .longScreenshot, .imageConvert, .imageCompress, .imageTargetSize, .imageToPDF, .audioJoin, .zipCompress:
            return true
        default:
            return false
        }
    }

    func accepts(_ url: URL) -> Bool {
        if self == .zipExtract { return ArchiveTool.suffix(url) != nil }
        if acceptedTypes.contains(.item) { return true }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        if (self == .imageWatermark || self == .longScreenshot) && type.conforms(to: .gif) { return false }
        return acceptedTypes.contains { type.conforms(to: $0) }
    }

    var removesWatermark: Bool { self == .imageWatermark || self == .videoWatermark }
}

struct ToolLaunch: Identifiable, Equatable {
    let id = UUID()
    let kind: ToolKind
    var inputs: [URL] = []
}

struct ToolboxView: View {
    @EnvironmentObject private var work: WorkStore
    @Environment(\.isActiveTab) private var isActiveTab
    @State private var active: ToolLaunch?
    @State private var filter: ToolCategory?
    @State private var search = ""

    private var tools: [ToolKind] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolKind.allCases.filter {
            (filter == nil || $0.category == filter) &&
            (query.isEmpty || "\($0.title) \($0.category.rawValue)".localizedStandardContains(query))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("工具").font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                FlowSearchField(prompt: "搜索工具", query: $search)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        FlowFilterChip(title: "全部", selected: filter == nil) { filter = nil }
                        ForEach(ToolCategory.allCases) { group in
                            FlowFilterChip(title: group.rawValue, selected: filter == group) { filter = group }
                        }
                    }
                }

                if tools.isEmpty {
                    EmptyHint(title: "没有找到工具", detail: "试试格式或工具名称。", systemImage: "magnifyingglass")
                } else {
                    ForEach(ToolCategory.allCases.filter { category in tools.contains { $0.category == category } }) { category in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(category.rawValue)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.bottom, 5)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(tools.filter { $0.category == category }) { tool in
                                Button { active = ToolLaunch(kind: tool) } label: {
                                    HStack(spacing: 11) {
                                        FlowIcon(symbol: tool.icon)
                                        Text(tool.title).font(.subheadline.weight(.medium))
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption)
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                    .foregroundStyle(Theme.textPrimary)
                                    .frame(minHeight: 52)
                                    .contentShape(Rectangle())
                                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("tool-\(tool.rawValue)")
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 600)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.pageBackground)
        .scrollDismissesKeyboard(.interactively)
        .sheet(item: $active) { launch in
            if launch.kind == .longScreenshot {
                LongScreenshotView(initialInputs: launch.inputs)
            } else {
                ToolRunView(kind: launch.kind, initialInputs: launch.inputs)
            }
        }
        .onAppear(perform: openRequested)
        .onChange(of: work.toolRequest) { _, _ in openRequested() }
        .onChange(of: isActiveTab) { _, active in if active { openRequested() } }
    }

    private func openRequested() {
        guard isActiveTab, let tool = work.toolRequest else { return }
        active = tool
        work.toolRequest = nil
    }
}

struct ToolRunView: View {
    let kind: ToolKind

    init(kind: ToolKind, initialInputs: [URL]) {
        self.kind = kind
        _inputs = State(initialValue: initialInputs)
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var work: WorkStore
    @EnvironmentObject private var files: FilesLibrary

    @State private var picking = false
    @State private var showLibrary = false
    @State private var showPhotos = false
    @State private var shareRequest: FileShareRequest?
    @State private var shareUnavailable = false
    @State private var importing = false
    @State private var inputs: [URL] = []
    @State private var scopes: [URL] = []
    @State private var job: UUID?
    @State private var formError: String?
    @State private var options = ToolOptions()
    @State private var targetKB = "500"
    @State private var gifStart = "0"
    @State private var gifDuration = "0"
    @State private var targetMB = "0"
    @State private var trimStart = "0"
    @State private var trimEnd = "0"
    @State private var confirmWatermarkUpload = false
    @State private var showWatermarkSettings = false
    @State private var watermarkKeySet = WatermarkAPIKey.read() != nil

    private var current: LocalWork? { work.local.first { $0.id == job } }
    private var running: Bool { current?.active ?? false }
    private var outputs: [URL] { (current?.paths ?? []).compactMap(work.paths.url) }

    private var photoFilter: PHPickerFilter? {
        switch kind {
        case .imageConvert, .imageCompress, .imageTargetSize, .imageToPDF, .gifToMP4, .imageWatermark: .images
        case .videoToGIF, .videoFrames, .videoToMP4, .videoCompress, .extractAudio, .videoWatermark: .videos
        default: nil
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        title
                        inputSection
                        if kind.removesWatermark { parameterSection }
                        if let first = inputs.first { preview(first) }
                        if !kind.removesWatermark { parameterSection }
                        if let current { processSection(current).id("process-section") }
                        if let formError { Text(formError).font(.footnote).foregroundStyle(Theme.danger) }
                    }
                    .frame(maxWidth: 600)
                    .padding(18)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(Theme.pageBackground)
                .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
                .onChange(of: job) { _, next in
                    if next != nil { scroll.scrollTo("process-section", anchor: .bottom) }
                }
            }
            .navigationTitle("工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: kind.acceptedTypes,
                          allowsMultipleSelection: kind.allowsMultiple) { result in
                switch result {
                case .success(let urls): choose(urls, secure: true)
                case .failure(let error): formError = error.localizedDescription
                }
            }
            .sheet(isPresented: $showLibrary) {
                localPicker
            }
            .sheet(isPresented: $showWatermarkSettings, onDismiss: {
                watermarkKeySet = WatermarkAPIKey.read() != nil
            }) {
                NavigationStack {
                    WatermarkAPISettingsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showWatermarkSettings = false }
                            }
                        }
                }
            }
            .confirmationDialog("使用 AI 去水印？", isPresented: $confirmWatermarkUpload, titleVisibility: .visible) {
                Button("上传并处理") { runWork(options) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("所选素材和蒙版会发送至 fal.ai。此请求可能产生费用。")
            }
            .sheet(isPresented: $showPhotos) {
                if let photoFilter {
                    ToolPhotoPicker(filter: photoFilter, limit: kind.allowsMultiple ? 30 : 1) { providers in
                        showPhotos = false
                        if !providers.isEmpty { Task { await importPhotos(providers) } }
                    }
                    .ignoresSafeArea()
                }
            }
            .sheet(item: $shareRequest) { ShareSheet(items: $0.urls) }
            .alert("无法分享文件", isPresented: $shareUnavailable) {
                Button("好", role: .cancel) {}
            } message: {
                Text("处理结果已移走或无法读取。")
            }
            .onDisappear { releaseScopes() }
        }
    }

    private var title: some View {
        HStack(spacing: 11) {
            FlowIcon(symbol: kind.icon, size: 43, emphasized: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let note = kind.capabilityNote {
                    Text(note).font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer()
        }
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("输入").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(inputs.count) 项").font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            if photoFilter != nil {
                Button { showPhotos = true } label: {
                    inputSource(kind.acceptedTypes.first == .movie ? "从相册选择视频" : "从相册选择",
                                icon: "photo.on.rectangle", detail: importing ? "正在导入" : nil)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-choose-photos")
                .disabled(running || importing)
            }

            Menu {
                Button("从 \(Theme.appDisplayName) 文件选择", systemImage: "tray") {
                    files.refresh()
                    showLibrary = true
                }
                Button("从系统文件选择", systemImage: "folder") { picking = true }
            } label: {
                inputSource(inputs.isEmpty ? "选择文件" : "更换文件", icon: "doc.badge.plus",
                            detail: kind.allowsMultiple ? "支持多选" : nil)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tool-choose-input")
            .disabled(running || importing)

            ForEach(inputs, id: \.self) { file in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(file.lastPathComponent).font(.footnote).lineLimit(2)
                        if let bytes = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                            Text(MediaToolkit.sizeLabel(Int64(bytes)))
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        if scopes.contains(file) { file.stopAccessingSecurityScopedResource() }
                        scopes.removeAll { $0 == file }
                        inputs.removeAll { $0 == file }
                        job = nil
                    } label: {
                        Image(systemName: "xmark").font(.caption).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityLabel("移除 \(file.lastPathComponent)")
                    .disabled(running)
                }
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            }
        }
    }

    private func inputSource(_ title: String, icon: String, detail: String?) -> some View {
        HStack(spacing: 10) {
            FlowIcon(symbol: icon, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                if let detail { Text(detail).font(.caption).foregroundStyle(Theme.textSecondary) }
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textSecondary)
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 10)
        .frame(minHeight: 48)
        .modifier(FlowSurface(radius: 11))
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func preview(_ file: URL) -> some View {
        switch kind {
        case .imageWatermark, .videoWatermark:
            WatermarkEditor(url: file, video: kind == .videoWatermark, areas: $options.watermarkAreas)
                .id(file)
                .disabled(running)
        case .gifToMP4:
            GIFFilePreview(url: file, height: 152)
        case .videoToGIF:
            ToolVideoPreview(url: file, from: read(gifStart), to: read(gifDuration) > 0 ? read(gifStart) + read(gifDuration) : .greatestFiniteMagnitude) { end, at, total in
                if end {
                    guard at > read(gifStart) else { formError = "终点要晚于起点"; return }
                    gifDuration = seconds(at - read(gifStart))
                } else {
                    gifStart = seconds(min(at, max(0, total - 0.1)))
                }
                formError = nil
            }
            .disabled(running)
        case .audioTrim:
            ToolVideoPreview(url: file, from: read(trimStart), to: read(trimEnd) > 0 ? read(trimEnd) : .greatestFiniteMagnitude) { end, at, total in
                if end {
                    guard at > read(trimStart) else { formError = "终点要晚于起点"; return }
                    trimEnd = seconds(at)
                } else {
                    trimStart = seconds(min(at, max(0, total - 0.1)))
                }
                formError = nil
            }
            .disabled(running)
        case .videoFrames, .videoToMP4, .videoCompress, .extractAudio:
            ToolVideoPreview(url: file)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var parameterSection: some View {
        switch kind {
        case .gifToMP4, .extractAudio, .videoToMP4:
            EmptyView()
        default:
            VStack(alignment: .leading, spacing: 11) {
                Text("处理设置").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 10) { parameters }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(FlowSurface())
                    .disabled(running)
            }
        }
    }

    @ViewBuilder
    private var parameters: some View {
        switch kind {
        case .longScreenshot:
            EmptyView()
        case .imageWatermark, .videoWatermark:
            Picker("去水印模式", selection: $options.watermarkMode) {
                ForEach(WatermarkMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("watermark-mode")
            if options.watermarkMode == .local {
                Text("本机快速修补，适合边角小水印和简单背景。").font(.footnote).foregroundStyle(Theme.textSecondary)
            } else {
                Text("fal.ai 会根据画面补全选区。视频使用相邻帧修补。").font(.footnote).foregroundStyle(Theme.textSecondary)
                Button(watermarkKeySet ? "管理 API 密钥" : "配置 fal.ai API 密钥") { showWatermarkSettings = true }
                    .frame(minHeight: 44)
            }
        case .imageConvert, .imageCompress:
            if kind == .imageConvert {
                Picker("格式", selection: $options.format) {
                    ForEach(MediaToolkit.ImageFormat.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            if kind == .imageCompress || options.format.supportsQuality {
                LabeledContent("质量", value: "\(Int(options.quality * 100))%")
                    .font(.footnote).monospacedDigit()
                Slider(value: $options.quality, in: 0.3...1.0) { Text("质量") }
            }
            slider("长边上限", value: $options.maxPixel, range: 640...6000, step: 20, unit: "px")
        case .imageTargetSize:
            numberField("大小上限（KB）", text: $targetKB)
            HStack {
                ForEach([300, 500, 800], id: \.self) { kb in
                    FlowFilterChip(title: "\(kb) KB", selected: targetKB == "\(kb)") { targetKB = "\(kb)" }
                }
            }
        case .videoToGIF:
            slider("帧率", value: $options.fps, range: 5...24, unit: "fps")
            slider("宽度", value: $options.width, range: 160...960, step: 8, unit: "px")
            numberField("起点（秒）", text: $gifStart)
            numberField("时长（0 表示到末尾）", text: $gifDuration)
        case .videoFrames:
            slider("抽取张数", value: $options.frameCount, range: 1...60, unit: "张")
        case .videoCompress:
            slider("高度上限", value: $options.maxHeight, range: 240...2160, step: 8, unit: "p")
            numberField("大小上限（MB，0 表示不限）", text: $targetMB)
        case .audioTrim:
            numberField("起点（秒）", text: $trimStart)
            numberField("终点（0 表示到末尾）", text: $trimEnd)
        case .audioJoin:
            Text("按选择顺序拼接。").font(.footnote).foregroundStyle(Theme.textSecondary)
        case .imageToPDF:
            Text("每张图单独成页，保留画面方向。").font(.footnote).foregroundStyle(Theme.textSecondary)
        case .zipCompress:
            LabeledContent("压缩格式") {
                Picker("压缩格式", selection: $options.archiveFormat) {
                    ForEach(ArchiveFormat.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        case .zipExtract:
            SecureField("解压密码（如有）", text: $options.archivePassword)
                .font(.footnote)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        default:
            EmptyView()
        }
    }

    private func slider(_ title: String, value: Binding<Int>, range: ClosedRange<Double>,
                        step: Double = 1, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LabeledContent(title, value: "\(value.wrappedValue) \(unit)")
                .font(.footnote).monospacedDigit()
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0) }),
                   in: range, step: step) { Text(title) }
        }
    }

    private func numberField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title).font(.footnote)
            Spacer(minLength: 6)
            TextField(title, text: text)
                .labelsHidden()
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .font(.footnote.monospacedDigit())
                .padding(.horizontal, 8)
                .frame(width: 78, height: 44)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private func processSection(_ item: LocalWork) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .failed(let error) = item.phase {
                Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Theme.danger)
            } else {
                WorkProgressReadout(status: item.status, progress: item.progress, moving: item.phase == .running,
                                    isComplete: item.phase == .done)
            }
            ForEach(outputs, id: \.self) { file in
                HStack(spacing: 8) {
                    FlowIcon(symbol: LocalFileItem.kind(for: file).systemImage, size: 30)
                    Text(file.lastPathComponent).font(.footnote).lineLimit(2)
                    Spacer(minLength: 2)
                    if outputs.count > 1 {
                        Button { shareOutputs([file]) } label: {
                            Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("分享 \(file.lastPathComponent)")
                    }
                }
            }
        }
        .padding(13)
        .modifier(FlowSurface())
    }

    private var bottomBar: some View {
        VStack(spacing: 7) {
            if let current, current.phase == .done {
                HStack(spacing: 8) {
                    Button {
                        work.locate(title: current.title, paths: current.paths, expandArchive: current.archive)
                        dismiss()
                    } label: {
                        Label("在文件中查看", systemImage: "folder").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(FlowButtonStyle(primary: true))

                    Button {
                        shareOutputs(outputs)
                    } label: {
                        Image(systemName: "square.and.arrow.up").frame(width: 44)
                    }
                    .buttonStyle(FlowButtonStyle())
                    .disabled(outputs.isEmpty)
                    .accessibilityLabel("分享处理结果")
                    .accessibilityIdentifier("tool-share-results")
                }
                Button("再次处理") { job = nil }
                    .font(.footnote).frame(minHeight: 32)
            } else {
                Button(action: start) {
                    Label(running ? (current?.status ?? "处理中") : actionTitle, systemImage: kind.icon)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(FlowButtonStyle(primary: true))
                .disabled(inputs.count < (kind == .audioJoin ? 2 : 1) || running || importing ||
                          (kind.removesWatermark && options.watermarkAreas.isEmpty))
                .accessibilityIdentifier("tool-start")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background {
            Theme.pageBackground.ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        }
    }

    private var actionTitle: String {
        guard kind.removesWatermark else { return "开始处理" }
        return options.watermarkMode == .ai ? "开始 AI 去水印" : "开始本机去水印"
    }

    private func shareOutputs(_ urls: [URL]) {
        shareRequest = FileShareRequest(urls)
        if shareRequest == nil { shareUnavailable = true }
    }

    private var localPicker: some View {
        NavigationStack {
            ToolLibraryPicker(kind: kind) { urls in
                choose(urls)
                showLibrary = false
            }
            .navigationTitle("\(Theme.appDisplayName) 文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("取消") { showLibrary = false } } }
        }
    }

    private func choose(_ urls: [URL], secure: Bool = false) {
        let accepted = urls.filter(kind.accepts)
        guard !accepted.isEmpty else {
            if !urls.isEmpty { formError = "这个工具无法处理所选文件的格式" }
            return
        }
        if kind.removesWatermark { options.watermarkAreas = [] }
        releaseScopes()
        scopes = secure ? accepted.filter { $0.startAccessingSecurityScopedResource() } : []
        inputs = accepted
        job = nil
        formError = accepted.count == urls.count ? nil : "已跳过格式不支持的文件"
    }

    private func releaseScopes() {
        scopes.forEach { $0.stopAccessingSecurityScopedResource() }
        scopes = []
    }

    private func read(_ text: String) -> Double {
        let value = Double(text.replacingOccurrences(of: ",", with: ".")) ?? 0
        return value.isFinite ? max(0, value) : 0
    }

    private func seconds(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private func start() {
        formError = nil
        if kind.removesWatermark && options.watermarkMode == .ai {
            guard watermarkKeySet else { showWatermarkSettings = true; return }
            confirmWatermarkUpload = true
            return
        }
        var request = options
        if kind == .videoToGIF {
            request.start = read(gifStart)
            request.duration = read(gifDuration)
        } else if kind == .audioTrim {
            request.start = read(trimStart)
            request.end = read(trimEnd)
        } else if kind == .imageTargetSize {
            guard let kb = Int(targetKB), kb > 0, kb <= Int.max / 1024 else { formError = "请输入有效的大小上限"; return }
            request.targetKB = kb
        } else if kind == .videoCompress {
            let mb = read(targetMB)
            guard mb < Double(Int64.max / (1024 * 1024)) else { formError = "请输入有效的大小上限"; return }
            request.targetMB = mb > 0 ? mb : nil
        }
        runWork(request)
    }

    private func runWork(_ request: ToolOptions) {
        job = work.start(kind, inputs: inputs, options: request)
    }

    private func importPhotos(_ providers: [NSItemProvider]) async {
        guard !providers.isEmpty, !importing else { return }
        importing = true
        formError = nil
        defer { importing = false }
        var urls: [URL] = []
        for provider in providers {
            guard let type = provider.registeredTypeIdentifiers.lazy.compactMap({ UTType($0) }).first(where: { actual in
                kind.acceptedTypes.contains { actual.conforms(to: $0) }
            }) else { continue }
            if let file = try? await ToolPhotoPicker.copyFile(from: provider, as: type) {
                urls.append(file)
            }
        }
        if !urls.isEmpty { choose(urls) }
        if urls.count < providers.count {
            formError = kind == .gifToMP4 && urls.isEmpty ? "请选择 GIF 动图" : "\(providers.count - urls.count) 项相册素材无法读取，可重试。"
        }
    }
}

struct ToolPhotoPicker: UIViewControllerRepresentable {
    let filter: PHPickerFilter
    let limit: Int
    var ordered = false
    let finish: ([NSItemProvider]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = filter
        configuration.selectionLimit = limit
        if ordered { configuration.selection = .ordered }
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let finish: ([NSItemProvider]) -> Void

        init(finish: @escaping ([NSItemProvider]) -> Void) { self.finish = finish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            finish(results.map(\.itemProvider))
        }
    }

    static func copyFile(from provider: NSItemProvider, as type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                    return
                }
                let actual = UTType(filenameExtension: url.pathExtension)
                let ext = actual?.conforms(to: type) == true ? url.pathExtension : (type.preferredFilenameExtension ?? url.pathExtension)
                let name = "相册-\(UUID().uuidString.prefix(12))"
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)")
                do {
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

struct ToolLibraryPicker: View {
    let kind: ToolKind
    let finish: ([URL]) -> Void
    @EnvironmentObject private var library: FilesLibrary
    @State private var selected: [URL] = []

    private var items: [LocalFileItem] {
        library.items.filter { kind.accepts($0.url) }
    }

    private var multiple: Bool { kind.allowsMultiple }

    var body: some View {
        Group {
            if items.isEmpty {
                EmptyHint(title: "暂无可用文件", detail: "可返回改用系统文件或相册。", systemImage: "folder")
            } else {
                List(items) { item in
                    Button {
                        if !multiple { finish([item.url]); return }
                        if selected.contains(item.url) { selected.removeAll { $0 == item.url } }
                        else { selected.append(item.url) }
                    } label: {
                        HStack {
                            FlowIcon(symbol: item.kind.systemImage, size: 33)
                            Text(item.displayName).font(.subheadline)
                            Spacer()
                            if multiple {
                                Image(systemName: selected.contains(item.url) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Theme.card)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.pageBackground)
        .safeAreaInset(edge: .bottom) {
            if multiple && !selected.isEmpty {
                Button("选择 \(selected.count) 项") { finish(selected) }
                    .buttonStyle(FlowButtonStyle(primary: true))
                    .padding()
            }
        }
    }
}
