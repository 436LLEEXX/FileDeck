import Foundation
import SwiftUI
import UIKit
import WebKit
import Combine

/// 一条被嗅探到的媒体。
struct SniffedMedia: Identifiable, Equatable {

    enum Kind: String {
        case hls      // m3u8 播放列表
        case video    // mp4/mkv/webm…
        case audio    // mp3/m4a/flac…
        case image    // 大图（图集用）
        case blob
        case fileBlob
        case mseBlob

        var label: String {
            switch self {
            case .hls: return "HLS"
            case .video: return "视频"
            case .audio: return "音频"
            case .image: return "图片"
            case .blob: return "网页媒体"
            case .fileBlob: return "网页媒体文件"
            case .mseBlob: return "网页视频流"
            }
        }

        var icon: String {
            switch self {
            case .hls: return "dot.radiowaves.left.and.right"
            case .video: return "film"
            case .audio: return "music.note"
            case .image: return "photo"
            case .blob: return "film"
            case .fileBlob: return "film"
            case .mseBlob: return "record.circle"
            }
        }

        var canDownload: Bool { self != .blob && self != .fileBlob && self != .mseBlob }
        var isPageMedia: Bool { self == .blob || self == .fileBlob || self == .mseBlob }
    }

    /// 用 URL 做 id：同一地址只留一条
    let id: String
    let url: URL
    let kind: Kind
    /// 发现它时所在的页面
    let pageHost: String
    let foundAt: Date

    var displayName: String {
        let last = url.lastPathComponent
        if last.isEmpty || last == "/" { return url.host ?? url.absoluteString }
        // 去掉过长的 query 残留
        return last.count > 80 ? String(last.prefix(80)) + "…" : last
    }
}

/// 网页媒体嗅探。
///
/// 为什么需要它：内置浏览器原来只靠油猴脚本（LinkSwift）抓直链，脚本没覆盖的站点就完全抓不到。
/// 这里换成**与站点无关**的做法 —— 注入一小段 JS，做三件事：
///   1. 扫 `<video>/<audio>/<img>`（MutationObserver + play 事件 + 定时兜底）；
///   2. hook `fetch` / `XMLHttpRequest.open`，凡是请求 m3u8/mp4/mp3 的地址都记下来；
///   3. hook `URL.createObjectURL`，把 blob 流标出来（这种拿不到直链，只能录制）。
///
/// 只做「发现」，下载仍走 `DirectDownloader`（m3u8 会自动交给 `HLSExporter` 封装）。
@MainActor
final class MediaSniffer: ObservableObject {

    @Published private(set) var items: [SniffedMedia] = []
    /// 最近一次有新增的时间，UI 用它做角标提示
    @Published private(set) var lastAddedAt: Date?

    /// 上限，防止长页面刷出成百上千条
    private let limit = 80

    var downloadable: [SniffedMedia] { items.filter { $0.kind.canDownload } }

    func ingest(url raw: String, kindHint: String?, pageHost: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.lowercased().hasPrefix("data:"),
              !trimmed.lowercased().hasPrefix("javascript:"),
              let url = URL(string: trimmed) else { return }

        // 已经是同一条就跳过（顺序不动）
        if items.contains(where: { $0.url == url }) { return }

        guard let kind = Self.kind(for: url, hint: kindHint) else { return }

        let item = SniffedMedia(
            id: url.absoluteString,
            url: url,
            kind: kind,
            pageHost: pageHost,
            foundAt: Date()
        )
        items.insert(item, at: 0)
        if items.count > limit {
            items.removeLast(items.count - limit)
        }
        lastAddedAt = Date()
    }

    func clear() {
        items.removeAll()
        lastAddedAt = nil
    }

    /// 扩展名判定。`hint` 来自 JS（它知道 Element 类型），但以 URL 为准。
    static func kind(for url: URL, hint: String? = nil) -> SniffedMedia.Kind? {
        if url.scheme?.lowercased() == "blob" {
            if hint == "fileBlob" { return .fileBlob }
            if hint == "mseBlob" { return .mseBlob }
            return .blob
        }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "m3u8", "m3u":
            return .hls
        case "mp4", "m4v", "mov", "webm", "mkv", "flv", "ts", "avi", "wmv", "mpg", "mpeg":
            return .video
        case "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus":
            return .audio
        case "jpg", "jpeg", "png", "webp", "heic", "gif":
            // 图片只接受 JS 明确报上来的（它已经按尺寸过滤过），避免把小图标也收进来
            return hint == "image" ? .image : nil
        default:
            return nil
        }
    }

    // MARK: - 注入脚本

    /// 在文档开始时就安装 hook（要赶在页面自己发请求之前），
    /// 所以 `forMainFrameOnly: false`，iframe 里的播放器也覆盖。
    static func makeUserScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    private static let source = """
    (function () {
      if (window.__bsSnifferInstalled) { return; }
      window.__bsSnifferInstalled = true;
      var seen = Object.create(null);
      function abs(u) {
        try { return new URL(u, location.href).href; } catch (e) { return null; }
      }
      function report(u, kind) {
        if (!u) { return; }
        var full = abs(u);
        if (!full || seen[full]) { return; }
        if (full.indexOf('data:') === 0) { return; }
        try {
          window.webkit.messageHandlers.sniff.postMessage({ url: full, kind: kind || '' });
          seen[full] = 1;
        } catch (e) {}
      }
      function looksMedia(u) {
        if (!u || typeof u !== 'string') { return false; }
        if (u.indexOf('blob:') === 0) { return true; }
        return /\\.(m3u8|mp4|m4v|mov|webm|mkv|flv|ts|mp3|m4a|aac|flac|wav|ogg)(\\?|#|$)/i.test(u);
      }
      // 1) DOM 扫描
      function scan() {
        try {
          document.querySelectorAll('video, audio').forEach(function (el) {
            var kind = el.tagName === 'AUDIO' ? 'audio' : 'video';
            if (el.currentSrc) { report(el.currentSrc, kind); }
            if (el.src) { report(el.src, kind); }
            el.querySelectorAll('source').forEach(function (s) { if (s.src) { report(s.src, kind); } });
          });
          document.querySelectorAll('img').forEach(function (img) {
            // naturalWidth 是原图尺寸，width 是布局尺寸；懒加载图可能只有其一
            var w = img.naturalWidth || img.width || 0;
            var h = img.naturalHeight || img.height || 0;
            if (w >= 600 && h >= 400) {
              report(img.currentSrc || img.src, 'image');
            }
          });
        } catch (e) {}
      }
      // 2) 网络 hook
      try {
        var open = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          try { if (looksMedia(url)) { report(url, ''); } } catch (e) {}
          return open.apply(this, arguments);
        };
      } catch (e) {}
      try {
        if (window.fetch) {
          var originalFetch = window.fetch;
          window.fetch = function (input) {
            try {
              var u = typeof input === 'string' ? input : (input && input.url);
              if (looksMedia(u)) { report(u, ''); }
            } catch (e) {}
            return originalFetch.apply(this, arguments);
          };
        }
      } catch (e) {}
      // 4) 变化时重扫
      try {
        new MutationObserver(function () { scan(); }).observe(document.documentElement || document, {
          childList: true, subtree: true
        });
      } catch (e) {}
      document.addEventListener('play', scan, true);
      document.addEventListener('loadedmetadata', scan, true);
      // 图片要等 onload 之后才有 naturalWidth，否则会被尺寸过滤漏掉
      document.addEventListener('load', scan, true);
      window.addEventListener('load', scan);
      // 定时兜底最多跑 40 次（100 秒），之后靠事件与 MutationObserver，避免长页面常驻轮询
      var scans = 0;
      var timer = setInterval(function () {
        scan();
        if (++scans >= 40) { clearInterval(timer); }
      }, 2500);
      scan();
    })();
    """
}

// MARK: - 结果面板

/// 嗅探结果列表：点一条下载，也可以整页全部加入队列。
struct SniffedMediaSheet: View {

    @ObservedObject var sniffer: MediaSniffer
    /// 下载一条（由调用方决定交给谁）
    let onDownload: (SniffedMedia) -> Void
    /// 一次性把整批塞进下载队列，避免逐条入队时反复刷新调度
    let onDownloadAll: ([SniffedMedia]) -> Void
    let onPageMedia: (SniffedMedia) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copiedURL: String?

    var body: some View {
        NavigationStack {
            Group {
                if sniffer.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 40))
                            .foregroundStyle(Theme.textSecondary)
                        Text("还没抓到媒体")
                            .font(.headline)
                        Text("在页面里播放一下视频，或用「播放后自动抓取」的站点点开播放器，这里就会列出来。")
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(sniffer.items) { item in
                                row(item)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("发现的媒体（\(sniffer.items.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空") { sniffer.clear() }
                        .disabled(sniffer.items.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !sniffer.downloadable.isEmpty {
                    Button {
                        onDownloadAll(sniffer.downloadable)
                        dismiss()
                    } label: {
                        Label("全部加入下载（\(sniffer.downloadable.count)）", systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(Theme.prominentText)
                    .tint(Theme.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
        }
    }

    private func row(_ item: SniffedMedia) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.kind.icon)
                .font(.system(size: 17))
                .foregroundStyle(item.kind.canDownload ? Theme.accent : Theme.warning)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.kind.isPageMedia ? item.kind.label : item.displayName)
                    .font(.subheadline)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.kind.label)
                    Text("·")
                    Text(item.pageHost)
                }
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            }

            Spacer(minLength: 4)

            if !item.kind.isPageMedia {
                Button {
                    copiedURL = item.url.absoluteString
                    UIPasteboard.general.string = item.url.absoluteString
                } label: {
                    Image(systemName: copiedURL == item.url.absoluteString ? "checkmark" : "doc.on.doc")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("复制链接")
            }

            if item.kind.canDownload {
                Button {
                    onDownload(item)
                } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.borderless)
                .tint(Theme.accent)
                .accessibilityLabel("下载")
            } else if item.kind == .fileBlob || item.kind == .mseBlob {
                Button(item.kind == .fileBlob ? "保存" : "开始捕获") {
                    dismiss()
                    onPageMedia(item)
                }
                .buttonStyle(.borderless)
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 44, minHeight: 44)
                .tint(Theme.accent)
                .accessibilityIdentifier(item.kind == .fileBlob ? "browser-save-blob" : "browser-start-capture")
            }
        }
        .padding(.vertical, 2)
    }
}
