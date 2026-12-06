import SwiftUI
import UIKit

/// 视频详情：展示真实可用的清晰度，不可用项禁用并解释原因。
struct MediaDetailView: View {

    let link: DetectedLink

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var media: ResolvedMedia
    @State private var selectedPartIndex: Int
    @State private var selectedQualityID: String?
    @State private var isRefreshing = false
    @State private var failure: SourceFailure?
    @State private var isSavingCover = false
    @State private var qualityFallbackNotice = false
    @State private var customName = ""
    @State private var showsRename = false
    @State private var omittedImages: Set<URL> = []

    private var album: [URL] { media.imageURLs ?? [] }

    init(link: DetectedLink, initialMedia: ResolvedMedia) {
        self.link = link
        _media = State(initialValue: initialMedia)
        _selectedPartIndex = State(initialValue: initialMedia.parts.first?.index ?? 0)
        _selectedQualityID = State(initialValue: initialMedia.bestAvailableQuality?.id)
    }

    private var currentPart: MediaPart? {
        media.parts.first { $0.index == selectedPartIndex } ?? media.parts.first
    }

    private var selectedQuality: QualityOption? {
        media.qualities.first { $0.id == selectedQualityID && $0.isSelectable }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    coverSection
                    metaSection
                    if media.parts.count > 1 { partsSection }
                    if album.isEmpty { qualitySection } else { albumSection }
                    if media.isExperimental || !Theme.isCharcoal { accessNote }
                    if let failure {
                        FailureCard(failure: failure) {
                            Task { await refreshPart(selectedPartIndex) }
                        }
                    }
                }
                .frame(maxWidth: 600)
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.pageBackground)
            .navigationTitle("内容详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
            .alert("操作失败", isPresented: Binding(
                get: { failure != nil },
                set: { if !$0 { failure = nil } }
            )) {
                Button("知道了", role: .cancel) { failure = nil }
            } message: {
                Text([failure?.errorDescription, failure?.recoverySuggestion]
                    .compactMap { $0 }.joined(separator: "\n\n"))
            }
        }
        .task {
            if selectedQualityID == nil {
                let picked = app.settings.preferredQuality.pick(from: media.qualities)
                selectedQualityID = picked.option?.id
                qualityFallbackNotice = picked.didFallback
            }
        }
    }

    // MARK: - 封面

    private var coverSection: some View {
        ZStack {
            if let coverURL = media.coverURL {
                AsyncImage(url: coverURL, transaction: Transaction(animation: .easeInOut(duration: 0.2))) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: .fill)
                    case .failure:
                        coverPlaceholder
                    case .empty:
                        ZStack {
                            Theme.field
                            ProgressView()
                        }
                    @unknown default:
                        coverPlaceholder
                    }
                }
            } else {
                coverPlaceholder
            }
        }
        .frame(height: 196)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            Text(media.durationLabel)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.black.opacity(0.55), in: Capsule())
                .foregroundStyle(.white)
                .padding(8)
        }
    }

    private var coverPlaceholder: some View {
        ZStack {
            LinearGradient(
                colors: [media.platform.tintColor.opacity(0.18), Theme.field],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "photo")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    // MARK: - 元信息

    private var metaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(media.title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                PlatformGlyph(platform: media.platform, size: 22)
                Text(media.author ?? "未知作者")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if let contentId = media.contentId {
                    Text(contentId)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: media.isExperimental ? "flask" : "checkmark.shield")
                    .font(.caption)
                Text(media.isExperimental ? "实验性解析" : "公开接口")
                    .font(.caption.weight(.semibold))
                Spacer()
                if media.isExperimental {
                    StatusChip(text: "可能失效", tint: Theme.warning, filled: true)
                }
            }
            .foregroundStyle(media.isExperimental ? Theme.warning : Theme.success)

            Text(media.accessNote)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("来源：\(media.sourceNote)")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (media.isExperimental ? Theme.warning : Theme.success).opacity(0.08),
            in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        )
    }

    // MARK: - 分 P

    private var partsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("分 P / 分集（\(media.parts.count)）")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                if isRefreshing {
                    ProgressView().controlSize(.mini)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(media.parts) { part in
                        let isSelected = part.index == selectedPartIndex
                        Button {
                            selectPart(part.index)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("P\(part.index + 1)")
                                    .font(.caption2.weight(.bold))
                                Text(part.title)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(isSelected ? Theme.accent.opacity(0.16) : Theme.card)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(isSelected ? Theme.accent : Theme.hairline, lineWidth: 1)
                            )
                            .foregroundStyle(isSelected ? Theme.accent : Theme.textPrimary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 清晰度

    private var qualitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("清晰度")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }

            if media.qualities.isEmpty {
                EmptyHint(title: "没有可用清晰度", detail: "服务端未返回任何可选档位", systemImage: "video.slash")
            } else {
                VStack(spacing: 6) {
                    ForEach(media.qualities) { option in qualityRow(option) }
                }
            }

            if qualityFallbackNotice {
                Text("你偏好的清晰度在该视频不可用，已自动选择最高可用档。")
                    .font(.caption2)
                    .foregroundStyle(Theme.warning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func qualityRow(_ option: QualityOption) -> some View {
        let isSelected = selectedQualityID == option.id
        return Button {
            guard option.isSelectable else { return }
            selectedQualityID = option.id
        } label: {
            HStack(alignment: .center, spacing: 9) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(option.label)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        if option.isHDR {
                            StatusChip(text: "HDR", tint: Theme.accent, filled: true)
                        }
                    }
                    if let reason = option.unavailableReason {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let warning = option.warningNote {
                        Text(warning)
                            .font(.caption2)
                            .foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                } else if !option.isSelectable {
                    Image(systemName: "lock").font(.caption).foregroundStyle(Theme.textSecondary)
                }
            }
            .foregroundStyle(option.isSelectable ? Theme.textPrimary : Theme.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(isSelected ? Theme.accentSoft : Theme.card, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(isSelected ? Theme.accentMuted : Theme.hairline) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!option.isSelectable)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 底部操作

    private var albumSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("图集 · \(album.count) 张").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 8)], spacing: 8) {
                ForEach(Array(album.enumerated()), id: \.offset) { index, url in
                    Button {
                        if !omittedImages.insert(url).inserted { omittedImages.remove(url) }
                    } label: {
                        GeometryReader { tile in
                            AsyncImage(url: url) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Image(systemName: "photo").foregroundStyle(Theme.textSecondary)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            .frame(width: tile.size.width, height: tile.size.height)
                            .background(Theme.field)
                            .clipped()
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: omittedImages.contains(url) ? "circle" : "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accentSolid)
                                    .padding(5)
                                    .background(.black.opacity(0.72), in: Circle())
                                    .padding(5)
                            }
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("第 \(index + 1) 张图片")
                    .accessibilityAddTraits(omittedImages.contains(url) ? [] : .isSelected)
                }
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if album.isEmpty, selectedQuality != nil {
                Button(customName.isEmpty ? "更改文件名" : customName, systemImage: "pencil") {
                    showsRename = true
                }
                .font(.footnote)
                .lineLimit(1)
                .frame(minHeight: 44)
                .alert("下载文件名", isPresented: $showsRename) {
                    TextField("留空沿用命名模板", text: $customName)
                    Button("确定") {}
                }
            }
            Button {
                enqueue()
            } label: {
                HStack(spacing: 8) {
                    if isRefreshing {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    Text(album.isEmpty ? (selectedQuality.map { "下载 \($0.shortLabel)" } ?? "选择清晰度后下载")
                         : "下载 \(album.filter { !omittedImages.contains($0) }.count) 张图片")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(FlowButtonStyle(primary: true))
            .disabled((album.isEmpty ? selectedQuality == nil : album.allSatisfy { omittedImages.contains($0) }) || isRefreshing)

            HStack(spacing: 10) {
                Button {
                    Task { await saveCover() }
                } label: {
                    Label(isSavingCover ? "保存中…" : "仅保存封面", systemImage: "photo")
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(media.coverURL == nil || isSavingCover)

                if let currentPart, !currentPart.hasPlayableVideo {
                    Text("该分 P 尚未解析媒体流")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Theme.pageBackground)
    }

    // MARK: - 动作

    private func enqueue() {
        if !album.isEmpty {
            let chosen = album.filter { !omittedImages.contains($0) }
            if app.directDownloader.enqueueChannelImages(chosen, title: media.title) > 0 {
                dismiss()
                app.work.openQueue()
            } else {
                failure = .noPlayableStream("图片已在下载队列中或暂时不可下载")
            }
            return
        }
        guard let quality = selectedQuality else { return }
        guard let currentPart, currentPart.hasPlayableVideo else {
            failure = .noPlayableStream("该分 P 尚未解析到媒体流，请切换后重试")
            return
        }
        if downloads.enqueue(media: media, partIndex: selectedPartIndex, quality: quality,
                             saveCover: app.settings.saveCoverByDefault, source: link, customName: customName) != nil {
            app.history.add(link, outcome: .downloaded)
            dismiss()
        } else {
            failure = .noPlayableStream("无法为该分 P 建立下载任务")
        }
    }

    private func selectPart(_ index: Int) {
        guard index != selectedPartIndex else { return }
        selectedPartIndex = index
        let existing = media.parts.first { $0.index == index }
        if existing?.hasPlayableVideo == true, let option = media.bestAvailableQuality {
            selectedQualityID = option.id
            return
        }
        Task { await refreshPart(index) }
    }

    private func refreshPart(_ index: Int) async {
        isRefreshing = true
        failure = nil
        defer { isRefreshing = false }
        do {
            let refreshed = try await app.registry.resolve(link: link, pageIndex: index)
            media = refreshed
            let picked = app.settings.preferredQuality.pick(from: refreshed.qualities)
            selectedQualityID = picked.option?.id
            qualityFallbackNotice = picked.didFallback
        } catch let sourceFailure as SourceFailure {
            failure = sourceFailure
        } catch {
            failure = .parseFailed(error.localizedDescription)
        }
    }

    private func saveCover() async {
        guard let coverURL = media.coverURL else { return }
        isSavingCover = true
        defer { isSavingCover = false }
        do {
            let client = HTTPClient(policy: app.settings.urlPolicy, timeout: app.settings.requestTimeout)
            let response = try await client.fetch(
                coverURL,
                platform: media.platform,
                allowedHosts: media.platform.trustedMediaHosts,
                maxBytes: 24 * 1024 * 1024
            )
            guard response.isSuccess else {
                throw SourceFailure.http(status: response.statusCode, host: coverURL.host ?? "-")
            }
            let ext = coverURL.pathExtension.isEmpty ? "jpg" : coverURL.pathExtension
            let name = FilenameSanitizer.make(
                platform: media.platform,
                author: media.author,
                title: media.title,
                contentId: media.contentId,
                quality: "cover",
                fileExtension: ext
            )
            let saved = try library.saveCover(
                data: response.data,
                proposedName: name,
                platform: media.platform,
                title: media.title,
                contentId: media.contentId
            )
            app.toast = "封面已保存：\(saved)"
        } catch let sourceFailure as SourceFailure {
            failure = sourceFailure
        } catch {
            failure = .parseFailed(error.localizedDescription)
        }
    }
}
