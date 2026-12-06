import Foundation

// MARK: - 模型

/// 一个 BT 任务的统计快照（对应 librqbit 的 TorrentStats 的 serde 输出）。
struct BTStats: Decodable {
    let state: String
    let progressBytes: UInt64
    let totalBytes: UInt64
    let finished: Bool
    let error: String?
    /// 实时下载速度（人类可读，如 "1.2 MB/s"）
    let downloadSpeed: String?
    /// 当前连上的 peer 数
    let peerCount: Int?
    /// 预计剩余时间
    let timeRemaining: String?

    enum CodingKeys: String, CodingKey {
        case state
        case progressBytes = "progress_bytes"
        case totalBytes = "total_bytes"
        case finished, error, live
    }

    // librqbit 的 LiveStats：
    //   live.download_speed.human_readable   ← 注意在 live 下，不在 snapshot 里
    //   live.snapshot.peer_count
    //   live.time_remaining.human_readable
    private struct Live: Decodable {
        let snapshot: Snapshot?
        let downloadSpeed: Speed?
        let timeRemaining: Remaining?

        enum CodingKeys: String, CodingKey {
            case snapshot
            case downloadSpeed = "download_speed"
            case timeRemaining = "time_remaining"
        }
        struct Snapshot: Decodable {
            let peer_stats: Peers?
            struct Peers: Decodable { let live: Int }
        }
        struct Speed: Decodable {
            let humanReadable: String?
            enum CodingKeys: String, CodingKey { case humanReadable = "human_readable" }
        }
        struct Remaining: Decodable {
            let humanReadable: String?
            enum CodingKeys: String, CodingKey { case humanReadable = "human_readable" }
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? c.decode(String.self, forKey: .state)) ?? "unknown"
        progressBytes = (try? c.decode(UInt64.self, forKey: .progressBytes)) ?? 0
        totalBytes = (try? c.decode(UInt64.self, forKey: .totalBytes)) ?? 0
        finished = (try? c.decode(Bool.self, forKey: .finished)) ?? false
        error = try? c.decode(String.self, forKey: .error)

        let live = try? c.decode(Live.self, forKey: .live)
        peerCount = live?.snapshot?.peer_stats?.live
        downloadSpeed = live?.downloadSpeed?.humanReadable
        timeRemaining = live?.timeRemaining?.humanReadable
    }

    var progress: Double? {
        totalBytes > 0 ? Double(progressBytes) / Double(totalBytes) : nil
    }

    var stateLabel: String {
        switch state {
        case "live": return finished ? "完成" : (peerCount == 0 ? "寻找可用节点" : "下载中")
        case "initializing": return "解析元数据"
        case "paused": return "已暂停"
        case "error": return "失败"
        default: return state
        }
    }
}

/// 进行中的 add 作业（磁力解析还没完成时先出现在这里）
struct BTJob: Decodable, Identifiable {
    let key: String
    let status: String
    let torrentId: Int?
    let error: String?

    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key, status, error
        case torrentId = "id"
    }
}

/// BT 任务（对应一次 add 成功的 torrent）
struct BTTorrent: Decodable, Identifiable {
    let id: Int
    let name: String
    let stats: BTStats
    let trackerHosts: [String]?
    let priorityFile: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, stats
        case trackerHosts = "tracker_hosts"
        case priorityFile = "priority_file"
    }

    var progressLabel: String {
        if let p = stats.progress {
            return String(format: "%.1f%%", p * 100)
        }
        return "—"
    }
}

/// 任务里的单个文件
struct BTFile: Identifiable, Hashable {
    let id: Int
    let name: String
    let size: UInt64

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// 能否直接用 AVPlayer 播（mp4/mov/m4v）
    var isNativePlayable: Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") || lower.hasSuffix(".mov")
    }

    /// 是不是视频文件（决定要不要给播放按钮）。
    /// 注意：ISO/IMG 这类镜像**不算**——Ubuntu 安装镜像里没有视频流，VLC 也播不了；
    /// 只有 DVD/蓝光的视频镜像才能播，这里不做猜测，一律不给播放入口。
    var isVideo: Bool {
        let exts: Set<String> = [
            "mp4", "mkv", "avi", "mov", "m4v", "ts", "webm", "flv", "wmv", "mpg", "mpeg", "rmvb", "3gp",
        ]
        return exts.contains((name as NSString).pathExtension.lowercased())
    }

    /// 文件类型（复用资料库那套判定，决定右侧该给「播放 / 预览 / 分享」哪个按钮）
    var kind: LocalFileItem.Kind {
        LocalFileItem.kind(for: URL(fileURLWithPath: name))
    }

    /// 能不能在 App 内预览（图片/文本/PDF/音频）
    var isPreviewable: Bool {
        switch kind {
        case .gif, .image, .text, .pdf, .audio: return true
        default: return false
        }
    }
}

// MARK: - 引擎封装

/// librqbit 的 C ABI 封装。所有调用串行化，跨语言边界只传 JSON 字符串。
enum BittorrentEngine {

    private static let queue = DispatchQueue(label: "com.bilisave.bt.ffi", qos: .userInitiated)
    private static var didInit = false

    /// 最近一次初始化失败的可读原因（UI 直接展示）
    private(set) static var lastError: String?

    /// 初始化引擎（不阻塞调用线程）。dataDir 是所有下载文件的根目录。
    /// downBps/upBps 为字节/秒，0 表示不限速。
    static func initializeAsync(dataDir: String, downBps: UInt32 = 0, upBps: UInt32 = 0) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: syncInitialize(dataDir: dataDir, downBps: downBps, upBps: upBps))
            }
        }
    }

    /// 同步版本（供调试钩子用；内部也是走串行队列，避免并发 init）
    @discardableResult
    static func initialize(dataDir: String, downBps: UInt32 = 0, upBps: UInt32 = 0) -> Bool {
        queue.sync { syncInitialize(dataDir: dataDir, downBps: downBps, upBps: upBps) }
    }

    private static func syncInitialize(dataDir: String, downBps: UInt32 = 0, upBps: UInt32 = 0) -> Bool {
        if didInit { return true }
        let started = Date()
        let rc = dataDir.withCString { bt_init_ex($0, downBps, upBps) }
        let cost = String(format: "%.2f", Date().timeIntervalSince(started))
        AppLog.info(AppLog.app, "BT: bt_init rc=\(rc)（\(cost)s）限速 下行=\(downBps) 上行=\(upBps)")

        if rc == 0 {
            didInit = true
            lastError = nil
            return true
        }
        // 优先用 Rust 侧返回的具体原因
        let detail = fetchLastError() ?? "错误码 \(rc)"
        lastError = "引擎启动失败：\(detail)"
        AppLog.error(AppLog.app, "BT: \(lastError ?? "")")
        return false
    }

    /// 取文件在本地的绝对路径（分享/导出用）。文件不存在或元数据未就绪时返回 nil。
    static func filePath(torrentId: Int, fileId: Int) -> String? {
        queue.sync {
            guard let c = bt_file_path(torrentId, fileId) else { return nil }
            defer { bt_string_free(c) }
            let path = String(validatingUTF8: c) ?? ""
            return path.isEmpty ? nil : path
        }
    }

    /// 设置任务只下载哪些文件（其余跳过）。传空数组表示全下。
    @discardableResult
    static func setOnlyFiles(torrentId: Int, fileIds: [Int]) -> Bool {
        queue.sync {
            guard let data = try? JSONSerialization.data(withJSONObject: fileIds),
                  let json = String(data: data, encoding: .utf8) else { return false }
            return json.withCString { bt_set_only_files(torrentId, $0) == 0 }
        }
    }

    /// 读取 Rust 侧记录的失败原因
    private static func fetchLastError() -> String? {
        guard let c = bt_last_error() else { return nil }
        defer { bt_string_free(c) }
        guard let s = String(validatingUTF8: c), !s.isEmpty else { return nil }
        return s
    }

    /// 添加磁力链接，立即返回 job key（元数据在后台异步解析）。
    static func addMagnet(_ magnet: String) -> String? {
        queue.sync {
            guard let obj = callJSON({ magnet.withCString { bt_add_magnet($0) } }),
                  obj["ok"] as? Bool == true,
                  let data = obj["data"] as? [String: Any],
                  let job = data["job"] as? String else { return nil }
            return job
        }
    }

    static func cancelJob(_ key: String) -> Bool {
        queue.sync { key.withCString { bt_cancel_job($0) == 0 } }
    }

    /// 添加 .torrent 文件（按路径读取），返回 torrent id。
    static func addFile(_ path: String) -> Int? {
        queue.sync {
            guard let obj = callJSON({ path.withCString { bt_add_file($0) } }),
                  obj["ok"] as? Bool == true,
                  let data = obj["data"] as? [String: Any],
                  let id = data["id"] as? Int else { return nil }
            return id
        }
    }

    /// 列出所有任务与进行中的 add 作业。canListen=false 表示只能出站连接。
    static func list() -> (torrents: [BTTorrent], jobs: [BTJob], canListen: Bool) {
        queue.sync {
            guard let obj = callJSON({ bt_list() }) else { return ([], [], true) }
            let decoder = JSONDecoder()
            let torrentsRaw = obj["torrents"] as? [[String: Any]] ?? []
            let jobsRaw = obj["jobs"] as? [[String: Any]] ?? []
            let torrents = torrentsRaw.compactMap { item -> BTTorrent? in
                guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
                return try? decoder.decode(BTTorrent.self, from: data)
            }
            let jobs = jobsRaw.compactMap { item -> BTJob? in
                guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
                return try? decoder.decode(BTJob.self, from: data)
            }
            let canListen = (obj["listen"] as? Bool) ?? true
            return (torrents, jobs, canListen)
        }
    }

    @discardableResult
    static func pause(id: Int) -> Bool {
        queue.sync { bt_pause(id) == 0 }
    }

    @discardableResult
    static func resume(id: Int) -> Bool {
        queue.sync { bt_resume(id) == 0 }
    }

    @discardableResult
    static func delete(id: Int, deleteFiles: Bool) -> Bool {
        queue.sync { bt_delete(id, deleteFiles ? 1 : 0) == 0 }
    }

    // MARK: - 文件与流式播放

    static func prioritizeFile(torrentId: Int, fileId: Int) -> Bool {
        queue.sync { bt_prioritize_file(torrentId, fileId) == 0 }
    }

    static func clearPriority(torrentId: Int) {
        queue.sync { bt_clear_priority(torrentId) }
    }

    /// 列出任务里的文件。
    static func files(torrentId: Int) -> [BTFile] {
        queue.sync {
            guard let obj = callJSON({ bt_files(torrentId) }),
                  obj["ok"] as? Bool == true,
                  let data = obj["data"] as? [String: Any],
                  let raw = data["files"] as? [[String: Any]] else { return [] }
            return raw.compactMap { item in
                guard let id = item["id"] as? Int,
                      let name = item["name"] as? String else { return nil }
                let size = (item["size"] as? NSNumber)?.uint64Value ?? 0
                return BTFile(id: id, name: name, size: size)
            }
        }
    }

    /// 启动本地流式服务，返回端口（失败返回 nil）。
    static func startStreamingServer() -> Int? {
        queue.sync {
            let port = bt_http_start()
            return port > 0 ? Int(port) : nil
        }
    }

    /// 播放 URL。fileId 对应 `files(torrentId:)` 里的 id。
    static func streamURL(torrentId: Int, fileId: Int) -> URL? {
        queue.sync {
            guard let c = bt_http_url(torrentId, fileId) else { return nil }
            defer { bt_string_free(c) }
            guard let s = String(validatingUTF8: c), !s.isEmpty else { return nil }
            return URL(string: s)
        }
    }

    // MARK: - 私有

    private static func callJSON(_ body: () -> UnsafeMutablePointer<CChar>?) -> [String: Any]? {
        guard let c = body() else { return nil }
        defer { bt_string_free(c) }
        guard let s = String(validatingUTF8: c),
              let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }
}
