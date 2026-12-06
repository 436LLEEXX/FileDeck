import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LongScreenshotView: View {
    let initialInputs: [URL]

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: FilesLibrary
    @EnvironmentObject private var work: WorkStore

    @State private var inputs: [URL] = []
    @State private var didLoadInitialInputs = false
    @State private var temporaryImports: Set<URL> = []
    @State private var scopes: [URL] = []
    @State private var showsFiles = false
    @State private var showsLibrary = false
    @State private var showsPhotos = false
    @State private var operation: Task<Void, Never>?
    @State private var runID: UUID?
    @State private var progress: Double?
    @State private var importing = false
    @State private var failure: String?
    @State private var preview: LongScreenshotStitcher.Result?
    @State private var previewImage: CGImage?
    @State private var saved: URL?

    private var video: URL? { inputs.count == 1 && Self.isMovie(inputs[0]) ? inputs[0] : nil }
    private var canStitch: Bool { video != nil || (inputs.count > 1 && !inputs.contains(where: Self.isMovie)) }
    private var busy: Bool { importing || operation != nil }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let preview, let previewImage {
                            resultView(preview, image: previewImage)
                        } else {
                            inputView
                        }
                        if let failure {
                            Label(failure, systemImage: "exclamationmark.circle")
                                .font(.footnote).foregroundStyle(Theme.danger)
                                .accessibilityIdentifier("longshot-error")
                        }
                    }
                    .id("longshot-content")
                    .frame(maxWidth: 600)
                    .padding(18)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: preview != nil) { _, _ in scroll.scrollTo("longshot-content", anchor: .top) }
            }
            .background(Theme.pageBackground)
            .navigationTitle("长截图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() }.disabled(busy) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
            .fileImporter(isPresented: $showsFiles, allowedContentTypes: ToolKind.longScreenshot.acceptedTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): replaceInputs(urls, securityScoped: true)
                case .failure(let error): failure = error.localizedDescription
                }
            }
            .sheet(isPresented: $showsLibrary) {
                NavigationStack {
                    ToolLibraryPicker(kind: .longScreenshot) { urls in
                        replaceInputs(urls)
                        showsLibrary = false
                    }
                    .navigationTitle("FileDeck 文件")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { showsLibrary = false } } }
                }
            }
            .sheet(isPresented: $showsPhotos) {
                ToolPhotoPicker(filter: .any(of: [.images, .videos]), limit: 30, ordered: true) { providers in
                    showsPhotos = false
                    if !providers.isEmpty { importPhotos(providers) }
                }
                .ignoresSafeArea()
            }
        }
        .onAppear {
            guard !didLoadInitialInputs else { return }
            didLoadInitialInputs = true
            if !initialInputs.isEmpty { replaceInputs(initialInputs) }
        }
        .onDisappear { reset() }
        .interactiveDismissDisabled(busy)
    }

    private var inputView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("拼接滚动画面", systemImage: "rectangle.portrait")
                .font(.title2.weight(.semibold))
            Text("选一段从上往下滚动的录屏，或按顺序选有重叠的截图。处理只在这台设备上进行。")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 8) {
                Button { showsPhotos = true } label: { Label("相册", systemImage: "photo.on.rectangle") }
                    .buttonStyle(FlowButtonStyle())
                    .accessibilityIdentifier("longshot-photos")
                Menu {
                    Button("FileDeck 文件", systemImage: "tray") {
                        library.refresh()
                        showsLibrary = true
                    }
                    Button("系统文件", systemImage: "folder") { showsFiles = true }
                } label: {
                    Label("文件", systemImage: "folder").frame(minHeight: 44).padding(.horizontal, 14)
                        .modifier(FlowSurface())
                }
                .accessibilityIdentifier("longshot-files")
            }
            .disabled(busy)

            #if DEBUG
            if #available(iOS 27.0, *) {
                LongScreenshotCapturePanel { url in
                    replaceInputs([url], owned: [url])
                    stitch()
                }
                .disabled(busy)
            }
            #endif

            if !inputs.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text(video == nil ? "拼接顺序" : "录屏素材")
                        .font(.subheadline.weight(.semibold)).padding(.bottom, 5)
                    ForEach(Array(inputs.enumerated()), id: \.element) { index, url in
                        inputRow(index: index, url: url)
                    }
                }
                .disabled(busy)
            }
        }
    }

    private func inputRow(index: Int, url: URL) -> some View {
        HStack(spacing: 7) {
            if video == nil {
                Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            Text(url.lastPathComponent).font(.footnote).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if video == nil && index > 0 {
                rowButton("上移", icon: "chevron.up") { inputs.swapAt(index - 1, index) }
            }
            if video == nil && index < inputs.count - 1 {
                rowButton("下移", icon: "chevron.down") { inputs.swapAt(index, index + 1) }
            }
            rowButton("移除", icon: "xmark") {
                inputs.remove(at: index)
                if temporaryImports.remove(url) != nil { try? FileManager.default.removeItem(at: url) }
                if let position = scopes.firstIndex(of: url) { scopes.remove(at: position).stopAccessingSecurityScopedResource() }
                failure = nil
            }
        }
        .frame(minHeight: 46)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func rowButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.caption).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.textSecondary)
        .accessibilityLabel(title)
    }

    private func resultView(_ preview: LongScreenshotStitcher.Result, image: CGImage) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("长图预览", systemImage: "rectangle.portrait").font(.headline)
                Spacer()
                Text("\(preview.width) × \(preview.height)").font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
            Text("采用 \(preview.usedFrames) 帧 · 去重 \(preview.skippedFrames) 帧")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            if preview.unmatchedFrames > 0 {
                Text("有 \(preview.unmatchedFrames) 帧未能匹配，请检查长图是否完整。")
                    .font(.footnote).foregroundStyle(Theme.warning)
            }
            Image(decorative: image, scale: 1)
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("拼接后的长截图")
            if let saved {
                Label(saved.lastPathComponent, systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(Theme.success)
            }
        }
        .accessibilityIdentifier("longshot-preview")
    }

    private var actionBar: some View {
        VStack(spacing: 8) {
            if importing { ProgressView("正在导入素材").frame(maxWidth: .infinity) }
            if let progress {
                ProgressView(value: progress, total: 1) { Text("正在匹配滚动画面") }
                    .tint(Theme.accent)
            }
            HStack(spacing: 8) {
                if operation != nil && !importing {
                    Button("取消拼接") { operation?.cancel() }
                        .buttonStyle(FlowButtonStyle())
                } else if preview != nil {
                    Button("返回素材") { discardPreview(); failure = nil }
                        .buttonStyle(FlowButtonStyle())
                    Button { save() } label: { Text(saved == nil ? "保存到 FileDeck" : "已保存").frame(maxWidth: .infinity) }
                        .buttonStyle(FlowButtonStyle(primary: true))
                        .disabled(saved != nil)
                        .accessibilityIdentifier("longshot-save")
                } else {
                    Button { stitch() } label: { Text("拼接预览").frame(maxWidth: .infinity) }
                        .buttonStyle(FlowButtonStyle(primary: true))
                        .disabled(!canStitch || busy)
                        .accessibilityIdentifier("longshot-stitch")
                }
            }
        }
        .frame(maxWidth: 600)
        .padding(.horizontal, 18).padding(.vertical, 9)
        .frame(maxWidth: .infinity)
        .background(Theme.pageBackground)
    }

    private static func isMovie(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    private func replaceInputs(_ urls: [URL], securityScoped: Bool = false, owned: Set<URL> = []) {
        releaseInputs()
        var seen = Set<URL>()
        inputs = urls.filter { ToolKind.longScreenshot.accepts($0) && seen.insert($0).inserted }
        scopes = securityScoped ? inputs.filter { $0.startAccessingSecurityScopedResource() } : []
        temporaryImports = owned.intersection(inputs)
        for url in owned.subtracting(temporaryImports) { try? FileManager.default.removeItem(at: url) }
        failure = if inputs.isEmpty {
            "请选一段录屏，或两张以上静态截图。"
        } else if video == nil && inputs.contains(where: Self.isMovie) {
            "每次只能选择一段录屏，截图请单独拼接。"
        } else {
            nil
        }
    }

    private func importPhotos(_ providers: [NSItemProvider]) {
        importing = true
        failure = nil
        operation = Task {
            var copied: [URL] = []
            for provider in providers {
                guard !Task.isCancelled else { break }
                let type: UTType = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ? .movie : .image
                if let url = try? await ToolPhotoPicker.copyFile(from: provider, as: type) { copied.append(url) }
            }
            if Task.isCancelled {
                copied.forEach { try? FileManager.default.removeItem(at: $0) }
            } else if copied.count != providers.count {
                copied.forEach { try? FileManager.default.removeItem(at: $0) }
                failure = "有 \(providers.count - copied.count) 项素材无法读取。请重新选择。"
            } else {
                replaceInputs(copied, owned: Set(copied))
            }
            importing = false
            operation = nil
        }
    }

    private func stitch() {
        guard !busy, canStitch else { return }
        let id = UUID()
        runID = id
        let urls = inputs
        let recording = video
        progress = 0
        failure = nil
        operation = Task {
            defer {
                if runID == id {
                    runID = nil
                    progress = nil
                    operation = nil
                }
            }
            let report: @Sendable (Double) -> Void = { value in
                Task { @MainActor in
                    if runID == id { progress = max(progress ?? 0, value) }
                }
            }
            do {
                let result = if let recording {
                    try await LongScreenshotStitcher.recording(recording, progress: report)
                } else {
                    try await LongScreenshotStitcher.screenshots(urls, progress: report)
                }
                guard !Task.isCancelled, runID == id else {
                    try? FileManager.default.removeItem(at: result.url)
                    return
                }
                guard let source = CGImageSourceCreateWithURL(result.url as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    try? FileManager.default.removeItem(at: result.url)
                    failure = "无法读出生成的长图。"
                    return
                }
                preview = result
                previewImage = image
            } catch is CancellationError {
                // Inputs remain available for a retry.
            } catch {
                if !Task.isCancelled, runID == id { failure = error.localizedDescription }
            }
        }
    }

    private func save() {
        guard let preview, saved == nil else { return }
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        let destination = MediaToolkit.uniqueURL("长截图-\(stamp).png")
        do {
            try FileManager.default.copyItem(at: preview.url, to: destination)
            saved = destination
            work.record(id: "longshot:" + UUID().uuidString, title: "长截图",
                        detail: "\(preview.width) × \(preview.height)", source: .tool, outputs: [destination])
        } catch {
            failure = error.localizedDescription
        }
    }

    private func releaseInputs() {
        scopes.forEach { $0.stopAccessingSecurityScopedResource() }
        scopes = []
        temporaryImports.forEach { try? FileManager.default.removeItem(at: $0) }
        temporaryImports = []
    }

    private func discardPreview() {
        if let url = preview?.url { try? FileManager.default.removeItem(at: url) }
        preview = nil
        previewImage = nil
        saved = nil
    }

    private func reset() {
        operation?.cancel()
        runID = nil
        releaseInputs()
        discardPreview()
    }
}

#if DEBUG
@available(iOS 27.0, *)
private struct LongScreenshotCapturePanel: View {
    let didCapture: (URL) -> Void
    @ObservedObject private var capture = LongScreenshotCapture.shared

    var body: some View {
        if capture.isAvailable {
            VStack(alignment: .leading, spacing: 8) {
                switch capture.phase {
                case .idle:
                    Button("试用屏幕采集", systemImage: "rectangle.inset.filled.and.person.filled") {
                        capture.requestCapture()
                    }
                    .buttonStyle(FlowButtonStyle())
                    Text("经系统确认后只录画面。由你滚动，回到 FileDeck 时结束。")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                case .awaitingConfirmation:
                    Label("等待系统确认", systemImage: "rectangle.badge.exclamationmark")
                case .starting:
                    ProgressView("准备屏幕采集")
                case .ready:
                    Label("可以切到要截图的页面并慢慢向下滚动", systemImage: "checkmark.circle")
                        .foregroundStyle(Theme.success)
                case .recording:
                    Label("正在采集画面", systemImage: "record.circle").foregroundStyle(Theme.danger)
                case .finishing:
                    ProgressView("正在结束屏幕采集")
                }
                if capture.phase == .ready || capture.phase == .recording {
                    Button("结束采集") { capture.stop() }
                        .buttonStyle(FlowButtonStyle())
                }
                if let message = capture.errorMessage {
                    Text(message).font(.footnote).foregroundStyle(Theme.danger)
                }
            }
            .onDisappear { capture.stop() }
            .onChange(of: capture.output, initial: true) { _, output in
                if output != nil, let url = capture.takeOutput() { didCapture(url) }
            }
        }
    }
}
#endif
