import Foundation

/// fal's signed file upload and asynchronous model endpoints.
struct WatermarkAPI {
    enum Error: LocalizedError {
        case keyRequired, invalidResponse, timeout, failed, http(Int)

        var errorDescription: String? {
            switch self {
            case .keyRequired: "先添加你的 fal.ai API 密钥"
            case .invalidResponse: "AI 服务返回的文件或请求信息无效"
            case .timeout: "AI 服务等待超时。可在 fal.ai 的请求记录中查看任务"
            case .failed: "AI 服务处理失败。可在 fal.ai 的请求记录中查看原因"
            case .http(401), .http(403): "fal.ai 拒绝了请求，请检查 API 密钥和账户权限"
            case .http(402): "fal.ai 账户余额不足"
            case .http(413): "素材大小超出 AI 服务的限制"
            case .http(429): "AI 服务请求过多，请稍后重试"
            case .http(let status): "AI 服务请求失败（HTTP \(status)）"
            }
        }
    }

    private struct Upload: Decodable {
        let uploadUrl: URL
        let fileUrl: URL
    }

    private struct Ticket: Decodable {
        let statusUrl: URL
        let responseUrl: URL
    }

    private struct State: Decodable {
        let status: String
        let error: String?
    }

    private struct Result: Decodable {
        struct File: Decodable { let url: URL }
        let image: File?
        let video: File?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let key: String
    private let session: URLSession

    init(key: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.key = key
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 75
        configuration.timeoutIntervalForResource = 900
        self.session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    func remove(source: URL, mask: URL, video: Bool, to output: URL,
                report: @Sendable (String, Double?) -> Void) async throws {
        defer { session.finishTasksAndInvalidate() }
        let type = video ? "video/mp4" : "image/png"
        report("正在上传素材到 fal.ai", nil)
        let media = try await upload(source, type: type)
        report("正在上传选区蒙版", nil)
        let mask = try await upload(mask, type: type)

        let endpoint = video ? "fal-ai/void-video-inpainting" : "fal-ai/bria/eraser"
        let body: [String: String] = video ? [
            "video_url": media.absoluteString,
            "quad_mask_video_url": mask.absoluteString,
            "prompt": "Fill the selected overlay area with the surrounding background, matching the original scene, textures and lighting across adjacent frames."
        ] : [
            "image_url": media.absoluteString,
            "mask_url": mask.absoluteString,
            "mask_type": "manual"
        ]
        let url = URL(string: "https://queue.fal.run/" + endpoint)!
        let ticket: Ticket = try await decode(url, method: "POST", json: body)
        guard Self.allowed(ticket.statusUrl, hosts: ["queue.fal.run"]),
              Self.allowed(ticket.responseUrl, hosts: ["queue.fal.run"]) else { throw Error.invalidResponse }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(900)
        while clock.now < deadline {
            let state: State = try await decode(ticket.statusUrl)
            switch state.status {
            case "COMPLETED":
                guard state.error == nil else { throw Error.failed }
                report("正在取回修补结果", nil)
                let result: Result = try await decode(ticket.responseUrl)
                guard let media = video ? result.video?.url : result.image?.url,
                      Self.allowed(media) else { throw Error.invalidResponse }
                let (file, response) = try await session.download(from: media)
                defer { try? FileManager.default.removeItem(at: file) }
                try Self.check(response)
                try FileManager.default.moveItem(at: file, to: output)
                return
            case "IN_QUEUE": report("AI 服务排队中", nil)
            case "IN_PROGRESS": report("AI 正在修补画面", nil)
            default: throw Error.failed
            }
            try await Task.sleep(for: .seconds(3))
        }
        throw Error.timeout
    }

    private func upload(_ file: URL, type: String) async throws -> URL {
        let endpoint = URL(string: "https://rest.alpha.fal.ai/storage/upload/initiate?storage_type=fal-cdn-v3")!
        let data: Upload = try await decode(endpoint, method: "POST", json: [
            "content_type": type, "file_name": UUID().uuidString + "." + file.pathExtension
        ])
        guard Self.allowed(data.uploadUrl), Self.allowed(data.fileUrl) else { throw Error.invalidResponse }
        var request = URLRequest(url: data.uploadUrl)
        request.httpMethod = "PUT"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.upload(for: request, fromFile: file)
        try Self.check(response)
        return data.fileUrl
    }

    private func decode<T: Decodable>(_ url: URL, method: String = "GET",
                                      json: [String: String]? = nil) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Key " + key, forHTTPHeaderField: "Authorization")
        if let json {
            request.httpBody = try JSONEncoder().encode(json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let result = try? decoder.decode(T.self, from: data) else { throw Error.invalidResponse }
        return result
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw Error.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw Error.http(http.statusCode) }
    }

    private static func allowed(_ url: URL, hosts: [String] = [
        "fal.media", "fal.ai", "fal-cdn.com", "storage.googleapis.com",
        "r2.cloudflarestorage.com", "amazonaws.com"
    ]) -> Bool {
        url.scheme?.lowercased() == "https" && (try? URLGuard().validate(url, allowedHosts: hosts)) != nil
    }
}
