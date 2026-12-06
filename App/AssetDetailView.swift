import AVFoundation
import AVKit
import SwiftUI

struct AssetDetailView: View {
    let item: AssetLibraryItem

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var assets: AssetCatalog
    @EnvironmentObject private var files: FilesLibrary
    @EnvironmentObject private var work: WorkStore
    @State private var labels = ""
    @State private var tagEditor = false
    @State private var tagError: String?
    @State private var preview: LocalFileItem?
    @State private var player = AVPlayer()
    @State private var legacyPlayer: LocalFileItem?
    @State private var playbackUnavailable = false
    @State private var duration = 0.0
    @State private var hasAudio = false
    @State private var position = 0.0
    @State private var start = 0.0
    @State private var end = 0.0
    @State private var scrubbing = false
    @State private var cues: [SRTCue] = []
    @State private var subtitleQuery = ""
    @State private var limit = 60
    @State private var selectedCue: SRTCue.ID?
    @State private var subtitleError: String?
    @State private var export: Task<Void, Never>?
    @State private var exportError: String?
    @State private var output: URL?

    private var subtitles: [LocalFileItem] {
        files.items.filter { $0.url.pathExtension.lowercased() == "srt" }
    }

    private var subtitle: LocalFileItem? {
        let file = item.file
        if file.url.pathExtension.lowercased() == "srt" { return file }
        if let id = assets.subtitle(item.id), let selected = subtitles.first(where: { $0.id == id }) { return selected }

        let base = file.url.deletingPathExtension().lastPathComponent
        let nearby = subtitles.filter { $0.url.deletingLastPathComponent() == file.url.deletingLastPathComponent() }
        return nearby.first { $0.url.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(base) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    heading
                    tags
                    let file = item.file
                    if file.kind == .video {
                        video(file)
                        transcript(jumpToVideo: true)
                    } else if file.url.pathExtension.lowercased() == "srt" {
                        transcript(jumpToVideo: false)
                    } else if file.isPreviewable {
                        Button("预览文件", systemImage: "eye") { preview = file }
                            .buttonStyle(FlowButtonStyle())
                    } else {
                        ShareLink(item: file.url) { Label("分享文件", systemImage: "square.and.arrow.up") }
                            .buttonStyle(FlowButtonStyle())
                    }
                }
                .frame(maxWidth: 600)
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.pageBackground)
            .navigationTitle("素材详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }.disabled(export != nil)
                }
            }
        }
        .onDisappear { player.pause(); export?.cancel() }
        .interactiveDismissDisabled(export != nil)
        .sheet(item: $preview) { FilePreviewSheet(items: [$0], startID: $0.id) }
        .videoPlayer(item: $legacyPlayer) { ($0.url, $0.displayName) }
        .task(id: item.file.url) { await loadVideo() }
        .task(id: subtitle) { await loadSubtitles() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                let seconds = player.currentTime().seconds
                if !scrubbing, player.rate != 0, seconds.isFinite, duration > 0 {
                    position = min(1, max(0, seconds / duration))
                }
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.title).font(.title2.weight(.semibold)).lineLimit(3).textSelection(.enabled)
            Text(item.source).font(.footnote).foregroundStyle(Theme.textSecondary)
            if item.file.displayName != item.title {
                Text(item.file.displayName).font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var tags: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(assets.tags(item.id).isEmpty ? "暂无标签" : assets.tags(item.id).joined(separator: " · "))
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 4)
                Button(tagEditor ? "取消" : "编辑标签", systemImage: "tag") {
                    tagEditor.toggle()
                    if tagEditor { labels = assets.tags(item.id).joined(separator: "，") }
                    tagError = nil
                }
                .font(.footnote.weight(.medium))
                .frame(minHeight: 44)
                .accessibilityIdentifier("asset-tags-edit")
            }
            if tagEditor {
                TextField("输入标签，用逗号分隔", text: $labels, axis: .vertical)
                    .lineLimit(1...3)
                    .padding(10)
                    .modifier(FlowSurface())
                    .accessibilityIdentifier("asset-tags-field")
                Button("保存标签") {
                    do { try assets.setTags(labels, for: item.id); tagEditor = false }
                    catch { tagError = "标签未保存，请重试。" }
                }
                .buttonStyle(FlowButtonStyle())
                .accessibilityIdentifier("asset-tags-save")
            }
            if let tagError { errorLabel(tagError) }
        }
    }

    @ViewBuilder
    private func video(_ file: LocalFileItem) -> some View {
        if duration > 0 {
            VStack(alignment: .leading, spacing: 9) {
                VideoPlayer(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .accessibilityIdentifier("asset-video")
                MediaFilmstrip(url: file.url, position: Binding(get: { position }, set: { seek($0 * duration) }),
                               duration: duration, selection: (start / duration)...(end / duration)) { phase in
                    switch phase {
                    case .began: scrubbing = true; player.pause()
                    case .ended, .cancelled: scrubbing = false
                    }
                }
                HStack {
                    Text(mediaTime(position * duration)).foregroundStyle(Theme.accent)
                        .accessibilityIdentifier("asset-position")
                    Spacer()
                    Text(mediaTime(duration)).foregroundStyle(Theme.textSecondary)
                }
                .font(.caption.monospacedDigit())
                Text("截取范围 \(mediaTime(start)) – \(mediaTime(end))")
                    .font(.footnote.monospacedDigit())
                    .accessibilityIdentifier("asset-cut-range")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { rangeButtons }
                    VStack(alignment: .leading, spacing: 8) { rangeButtons }
                }
                .buttonStyle(FlowButtonStyle())
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { exportButtons(file) }
                    VStack(alignment: .leading, spacing: 8) { exportButtons(file) }
                }
                .buttonStyle(FlowButtonStyle())
                if export != nil {
                    HStack {
                        ProgressView("正在导出副本")
                        Spacer()
                        Button("取消导出") { export?.cancel() }
                    }
                    .font(.footnote)
                }
                if let exportError { errorLabel(exportError) }
                if let output {
                    Button("在文件中查看副本", systemImage: "folder") {
                        if let id = work.paths.relative(output) {
                            dismiss()
                            work.locate(title: output.lastPathComponent, paths: [id])
                        }
                    }
                    .buttonStyle(FlowButtonStyle())
                    .accessibilityIdentifier("asset-export-result")
                    ShareLink(item: output) { Label("分享副本", systemImage: "square.and.arrow.up") }
                        .buttonStyle(FlowButtonStyle())
                }
            }
        } else if playbackUnavailable {
            Text("此格式无法在详情中剪辑，可用全格式播放器打开，或先用工具转为 MP4。")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
            Button("打开播放器", systemImage: "play.rectangle") { legacyPlayer = file }
                .buttonStyle(FlowButtonStyle())
        } else {
            ProgressView("读取视频")
        }
    }

    @ViewBuilder
    private var rangeButtons: some View {
        Button("设为起点") {
            start = min(end, position * duration)
            exportError = nil
        }
        .accessibilityIdentifier("asset-start")
        Button("设为终点") {
            end = max(start, position * duration)
            exportError = nil
        }
        .accessibilityIdentifier("asset-end")
    }

    @ViewBuilder
    private func exportButtons(_ file: LocalFileItem) -> some View {
        Button("保存片段", systemImage: "scissors") { exportFile(file, audio: false) }
            .accessibilityIdentifier("asset-export")
            .disabled(export != nil || end - start < 0.1)
        if hasAudio {
            Button("提取音轨", systemImage: "waveform") { exportFile(file, audio: true) }
                .accessibilityIdentifier("asset-audio")
                .disabled(export != nil)
        }
    }

    private func transcript(jumpToVideo: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("字幕").font(.headline)
                Spacer()
                if jumpToVideo && !subtitles.isEmpty {
                    Menu {
                        Button("自动匹配同名字幕") { associate(nil) }
                        ForEach(subtitles) { file in
                            Button(file.displayName) { associate(file.id) }
                        }
                    } label: {
                        Text("选择字幕").font(.footnote).frame(minHeight: 44)
                    }
                }
            }
            if let subtitleError { errorLabel(subtitleError) }
            if subtitle == nil {
                Text("暂无 SRT 字幕。可在素材库导入 SRT，再从这里选择。")
                    .font(.footnote).foregroundStyle(Theme.textSecondary)
            } else if !cues.isEmpty {
                FlowSearchField(prompt: "搜索台词", query: $subtitleQuery)
                    .accessibilityIdentifier("asset-subtitle-search")
                    .onChange(of: subtitleQuery) { _, _ in limit = 60 }
                let keyword = subtitleQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches = keyword.isEmpty ? cues : cues.filter { $0.text.localizedStandardContains(keyword) }
                if matches.isEmpty {
                    Text("没有找到台词").font(.footnote).foregroundStyle(Theme.textSecondary)
                }
                if let subtitle {
                    Text(subtitle.displayName).font(.caption).foregroundStyle(Theme.textSecondary)
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matches.prefix(limit)) { cue in
                        if jumpToVideo && duration > 0 && cue.start < duration {
                            Button {
                                player.pause()
                                seek(cue.start)
                                selectedCue = cue.id
                            } label: { cueRow(cue) }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("asset-cue:\(cue.id)")
                                .accessibilityAddTraits(cue.id == selectedCue ? .isSelected : [])
                        } else {
                            cueRow(cue)
                        }
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                    }
                }
                if matches.count > limit {
                    Button("显示更多台词") { limit += 60 }
                        .buttonStyle(FlowButtonStyle())
                }
            }
        }
    }

    private func cueRow(_ cue: SRTCue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(mediaTime(cue.start)).font(.caption.monospacedDigit()).foregroundStyle(Theme.accent)
            Text(cue.text).font(.subheadline).foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Theme.danger)
    }

    private func associate(_ id: String?) {
        do { try assets.setSubtitle(id, for: item.id) }
        catch { subtitleError = "无法保存字幕关联，请重试。" }
    }

    private func seek(_ seconds: Double) {
        guard duration > 0 else { return }
        let time = min(duration, max(0, seconds))
        position = time / duration
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func loadVideo() async {
        let file = item.file
        guard file.kind == .video else { return }
        let asset = AVURLAsset(url: file.url)
        do {
            let seconds = try await asset.load(.duration).seconds
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard !Task.isCancelled else { return }
            guard seconds.isFinite, seconds > 0, !tracks.isEmpty, try await asset.load(.isPlayable) else {
                playbackUnavailable = true
                return
            }
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            duration = seconds
            end = seconds
            hasAudio = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
        } catch { if !Task.isCancelled { playbackUnavailable = true } }
    }

    private func loadSubtitles() async {
        cues = []
        selectedCue = nil
        limit = 60
        subtitleError = nil
        guard let url = subtitle?.url else { return }
        do {
            let loaded = try await Task.detached(priority: .userInitiated) { try SRTCue.read(url) }.value
            if !Task.isCancelled { cues = loaded }
        } catch {
            if !Task.isCancelled { subtitleError = error.localizedDescription }
        }
    }

    private func exportFile(_ file: LocalFileItem, audio: Bool) {
        guard export == nil else { return }
        let from = start
        let to = end
        player.pause()
        exportError = nil
        output = nil
        export = Task {
            defer { export = nil }
            let manager = FileManager.default
            let directory = MediaToolkit.outputDirectory
            let staging = directory.appendingPathComponent(".asset-" + UUID().uuidString, isDirectory: true)
            defer { try? manager.removeItem(at: staging) }
            do {
                try manager.createDirectory(at: staging, withIntermediateDirectories: false)
                let temp = if audio {
                    try await MediaToolkit.extractAudio(file.url, to: staging)
                } else {
                    try await MediaToolkit.trimVideo(file.url, start: from, end: to, to: staging)
                }
                try Task.checkCancellation()
                let destination = MediaToolkit.uniqueURL(temp.lastPathComponent, in: directory)
                try manager.moveItem(at: temp, to: destination)
                work.record(id: "asset-export:" + UUID().uuidString, title: destination.lastPathComponent,
                            detail: (audio ? "提取音轨" : "视频片段") + " · " + item.title,
                            source: .tool, outputs: [destination])
                output = destination
            } catch is CancellationError {
                exportError = "已取消导出，可继续调整后重试。"
            } catch {
                exportError = "导出失败。\(error.localizedDescription) 可调整片段或转换格式后重试。"
            }
        }
    }
}
