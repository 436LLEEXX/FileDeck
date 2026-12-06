import Foundation

/// IDM 式分段下载器。
///
/// 原理：HTTP/1.1 的 `Range` 头允许客户端只请求文件的一部分。把一个文件切成 N 段、
/// 用 N 条连接并行拉，再按顺序拼接 —— 在服务器**单连接限速**的场景下能成倍提速。
///
/// 只对**支持 Range 的直链**生效：
/// - 探测请求用 `Range: bytes=0-0`，只有返回 **206 + Content-Range** 才算支持；
/// - 有些 CDN 会忽略 Range 直接回 200 全量，这种情况自动回退单连接；
/// - 太小的文件（< 12MB）切段收益小于开销，也走单连接。
///
/// 内存安全：用 `URLSessionDataTask` 的流式回调逐块写盘，不会把整段读进内存。
@MainActor
final class SegmentedDownloader: NSObject {

    static let shared = SegmentedDownloader()

    struct Probe {
        let total: Int64
        let supportsRange: Bool
    }

    /// 一段的运行时状态
    private struct Chunk {
        let index: Int
        let handle: FileHandle
        var received: Int64
    }

    private var chunks: [Int: Chunk] = [:]          // taskIdentifier → chunk
    private var expectedTotal: Int64 = 0
    private var receivedTotal: Int64 = 0
    private var pendingCount = 0
    private var failure: Error?
    private var progressHandler: ((Int64, Int64) -> Void)?
    private var completion: CheckedContinuation<Void, Error>?
    private var segmentCount = 0
    private var destination: URL?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 3
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 每条连接各自一个请求，这里放大并发上限
        config.httpMaximumConnectionsPerHost = 8
        ProxyStore.current.apply(to: config)
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    // MARK: - 探测

    /// 用 `Range: bytes=0-0` 探测。返回 206 且带 Content-Range 才算支持分段。
    static func probe(_ request: URLRequest) async -> Probe {
        var probe = request
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        probe.timeoutInterval = 15

        let session = ProxyStore.session(timeout: 15, resourceTimeout: 30)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.bytes(for: probe),
              let http = response as? HTTPURLResponse else {
            return Probe(total: 0, supportsRange: false)
        }
        if http.statusCode == 206,
           let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let totalPart = contentRange.split(separator: "/").last,
           let total = Int64(totalPart) {
            return Probe(total: total, supportsRange: true)
        }
        return Probe(total: http.statusCode == 200 ? max(0, http.expectedContentLength) : 0, supportsRange: false)
    }

    // MARK: - 下载

    /// 并行下载到 destination。`progress` 回调 (已收字节, 总字节)。
    func download(
        _ request: URLRequest,
        total: Int64,
        segments: Int = 4,
        to destination: URL,
        progress: @escaping (Int64, Int64) -> Void
    ) async throws {
        guard total > 0 else { throw DownloadSegmentError.invalidSize }

        // 每段至少 4MB，避免小文件切太碎
        let count = max(1, min(segments, Int(total / (4 * 1024 * 1024))))
        segmentCount = count
        self.destination = destination

        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)

        // 建段文件
        var handles: [Int: FileHandle] = [:]
        for index in 0..<count {
            let url = Self.chunkURL(destination: destination, index: index)
            try? FileManager.default.removeItem(at: url)
            guard FileManager.default.createFile(atPath: url.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: url) else {
                handles.values.forEach { try? $0.close() }
                throw DownloadSegmentError.cannotCreateChunk
            }
            handles[index] = handle
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.completion = continuation
            self.expectedTotal = total
            self.receivedTotal = 0
            self.pendingCount = count
            self.failure = nil
            self.progressHandler = progress
            self.chunks.removeAll()

            for index in 0..<count {
                let start = total * Int64(index) / Int64(count)
                let end = total * Int64(index + 1) / Int64(count) - 1
                var req = request
                req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")

                let task = session.dataTask(with: req)
                task.taskDescription = "seg:\(index)"
                if let handle = handles[index] {
                    chunks[task.taskIdentifier] = Chunk(index: index, handle: handle, received: 0)
                }
                task.resume()
            }
        }
    }

    /// 取消当前下载并清理
    func cancel() {
        session.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    func invalidate() {
        session.finishTasksAndInvalidate()
    }

    // MARK: - 收尾

    private func finish() {
        let handler = progressHandler
        let total = expectedTotal
        let destination = self.destination
        let count = segmentCount
        let failure = self.failure

        progressHandler = nil
        defer { self.destination = nil }

        if let failure {
            cleanupChunks()
            completion?.resume(throwing: failure)
            completion = nil
            return
        }

        guard let destination else {
            cleanupChunks()
            completion?.resume(throwing: DownloadSegmentError.noDestination)
            completion = nil
            return
        }

        do {
            guard receivedTotal == total else { throw DownloadSegmentError.invalidSize }
            try assemble(count: count, to: destination)
            handler?(total, total)
            completion?.resume()
        } catch {
            cleanupChunks()
            completion?.resume(throwing: error)
        }
        completion = nil
    }

    /// 按顺序把段文件拼成一个文件
    private func assemble(count: Int, to destination: URL) throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let output = try? FileHandle(forWritingTo: destination) else {
            throw DownloadSegmentError.cannotCreateChunk
        }
        defer { try? output.close() }

        for index in 0..<count {
            let url = Self.chunkURL(destination: destination, index: index)
            guard let input = try? FileHandle(forReadingFrom: url) else {
                throw DownloadSegmentError.missingChunk(index)
            }
            while let block = try input.read(upToCount: 8 * 1024 * 1024), !block.isEmpty {
                try output.write(contentsOf: block)
            }
            try? input.close()
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func cleanupChunks() {
        for chunk in chunks.values {
            try? chunk.handle.close()
        }
        chunks.removeAll()
        if let destination {
            for index in 0..<segmentCount {
                try? FileManager.default.removeItem(at: Self.chunkURL(destination: destination, index: index))
            }
        }
    }

    private nonisolated static func chunkURL(destination: URL, index: Int) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".seg\(index)")
    }
}

// MARK: - 回调

extension SegmentedDownloader: URLSessionDataDelegate {

    nonisolated func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        MainActor.assumeIsolated {
            guard var chunk = chunks[dataTask.taskIdentifier] else { return }
            do {
                try chunk.handle.write(contentsOf: data)
            } catch {
                failure = failure ?? error
                dataTask.cancel()
                return
            }
            chunk.received += Int64(data.count)
            chunks[dataTask.taskIdentifier] = chunk

            receivedTotal += Int64(data.count)
            progressHandler?(receivedTotal, expectedTotal)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        MainActor.assumeIsolated {
            guard let chunk = chunks.removeValue(forKey: task.taskIdentifier) else { return }
            try? chunk.handle.close()

            if let error {
                failure = failure ?? error
            }
            pendingCount -= 1
            if pendingCount <= 0 {
                finish()
            }
        }
    }
}

// MARK: - 错误

enum DownloadSegmentError: LocalizedError {
    case invalidSize
    case cannotCreateChunk
    case missingChunk(Int)
    case noDestination

    var errorDescription: String? {
        switch self {
        case .invalidSize: return "文件大小未知，无法分段"
        case .cannotCreateChunk: return "无法创建分段临时文件"
        case .missingChunk(let index): return "分段 \(index) 缺失"
        case .noDestination: return "缺少输出路径"
        }
    }
}
