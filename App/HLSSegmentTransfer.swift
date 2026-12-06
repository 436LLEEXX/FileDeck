import Foundation

/// Downloads finished HLS playlists before handing local tracks to the MP4 muxer.
enum HLSSegmentTransfer {
    static func export(
        remoteURL: URL,
        headers: [String: String]?,
        outputURL: URL,
        allowSilent: Bool,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> Remuxer.Inspection {
        let fetcher = Fetcher(origin: remoteURL, headers: headers ?? [:])
        let (video, alternateAudio) = try await fetcher.tracks(remoteURL)
        let audio: [HLSPlaylist.Segment]?
        if let alternateAudio {
            audio = try await fetcher.media(alternateAudio)
        } else {
            audio = nil
        }
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let count = Double(video.count + (audio?.count ?? 0))
        let videoURL = try await fetcher.assemble(video, in: workspace, name: "video") {
            progress?($0 / count * 0.9)
        }
        let staged = workspace.appendingPathComponent("result.mp4")
        let videoMP4 = try await mp4(from: videoURL, in: workspace)
        if let audio {
            let audioURL = try await fetcher.assemble(audio, in: workspace, name: "audio") {
                progress?((Double(video.count) + $0) / count * 0.9)
            }
            let audioMP4 = try await mp4(from: audioURL, in: workspace)
            _ = try await Remuxer.merge(videoURL: videoMP4, audioURL: audioMP4, outputURL: staged)
        } else {
            try FileManager.default.moveItem(at: videoMP4, to: staged)
        }

        let inspected = try await Remuxer.inspect(fileURL: staged, expectsAudio: !allowSilent || audio != nil)
        let expectedDuration = video.map(\.duration).reduce(0, +)
        guard abs(inspected.duration - expectedDuration) <= max(1.5, expectedDuration * 0.025) else {
            throw SourceFailure.remuxFailed("HLS 封装后的时长与分片清单不一致")
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staged, to: outputURL)
        progress?(1)
        return inspected
    }

    private static func mp4(from input: URL, in workspace: URL) async throws -> URL {
        if input.pathExtension == "mp4" { return input }
        let output = workspace.appendingPathComponent(input.deletingPathExtension().lastPathComponent + "-muxed.mp4")
        // VLC's standard output module remuxes local TS/AAC without rendering or re-encoding them.
        guard let instance = libvlc_new(0, nil) else { throw SourceFailure.remuxFailed("无法启动 MPEG-TS 封装器") }
        defer { libvlc_release(instance) }
        guard let media = libvlc_media_new_location(input.absoluteString) else {
            throw SourceFailure.remuxFailed("无法读取本地 HLS 分片")
        }
        defer { libvlc_media_release(media) }
        // The destination uses an app-created filename and folder. Escape path delimiters for VLC's option syntax.
        let path = output.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        libvlc_media_add_option_flag(media, ":demux=avformat", UInt32(libvlc_media_option_trusted))
        libvlc_media_add_option_flag(media, ":sout=#standard{access=file,mux=mp4,dst='\(path)'}",
                                     UInt32(libvlc_media_option_trusted))
        guard let player = libvlc_media_player_new_from_media(instance, media) else {
            throw SourceFailure.remuxFailed("无法创建 MPEG-TS 封装任务")
        }
        defer {
            _ = libvlc_media_player_stop_async(player)
            libvlc_media_player_release(player)
        }
        guard libvlc_media_player_play(player) == 0 else {
            throw SourceFailure.remuxFailed("无法启动 MPEG-TS 封装任务")
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(300))
        while clock.now < deadline {
            try Task.checkCancellation()
            let state = libvlc_media_player_get_state(player)
            if state == libvlc_Error { throw SourceFailure.remuxFailed("MPEG-TS 轨道无法封装到 MP4") }
            if state == libvlc_Stopped, FileManager.default.fileExists(atPath: output.path) { return output }
            try await Task.sleep(for: .milliseconds(75))
        }
        throw SourceFailure.remuxFailed("MPEG-TS 封装超时")
    }

    private final class Fetcher {
        let origin: URL
        let headers: [String: String]
        let redirect: Redirect
        let session: URLSession
        var keys: [URL: Data] = [:]

        init(origin: URL, headers: [String: String]) {
            self.origin = origin
            self.headers = headers
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.timeoutIntervalForRequest = 30
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            ProxyStore.current.apply(to: configuration)
            redirect = Redirect(origin: origin)
            session = URLSession(configuration: configuration, delegate: redirect, delegateQueue: nil)
        }

        deinit { session.invalidateAndCancel() }

        func tracks(_ url: URL) async throws -> ([HLSPlaylist.Segment], URL?) {
            switch try await playlist(url) {
            case .media(let segments): return (segments, nil)
            case .master(let variants, let audio):
                guard let variant = variants.first else { throw HLSPlaylist.Failure.invalid }
                let renditions = audio.filter { $0.group == variant.audioGroup }
                let selected = renditions.first(where: \.isDefault) ?? renditions.first
                return (try await media(variant.url), selected?.url)
            }
        }

        func media(_ url: URL) async throws -> [HLSPlaylist.Segment] {
            guard case .media(let segments) = try await playlist(url) else { throw HLSPlaylist.Failure.unsupported }
            return segments
        }

        func assemble(_ segments: [HLSPlaylist.Segment], in workspace: URL, name: String,
                      progress: (Double) -> Void) async throws -> URL {
            guard let first = segments.first else { throw HLSPlaylist.Failure.invalid }
            let suffix = first.initialization == nil ? (name == "audio" ? "aac" : "ts") : "mp4"
            let output = workspace.appendingPathComponent(name + "." + suffix)
            guard FileManager.default.createFile(atPath: output.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            if let initialization = first.initialization {
                try handle.write(contentsOf: try await bytes(initialization))
            }
            for (index, segment) in segments.enumerated() {
                try Task.checkCancellation()
                try handle.write(contentsOf: try await bytes(segment.resource))
                progress(Double(index + 1))
            }
            return output
        }

        private func playlist(_ url: URL) async throws -> HLSPlaylist {
            let (data, http) = try await request(url, limit: 4 * 1024 * 1024)
            return try HLSPlaylist.parse(data, base: http.url ?? url)
        }

        private func bytes(_ resource: HLSPlaylist.Resource) async throws -> Data {
            let (data, _) = try await request(resource.url, range: resource.range, limit: 128 * 1024 * 1024)
            guard let encryption = resource.encryption else { return data }
            let key: Data
            if let cached = keys[encryption.url] {
                key = cached
            } else {
                key = try await request(encryption.url, limit: kCCKeySizeAES128).0
                guard key.count == kCCKeySizeAES128 else { throw HLSPlaylist.Failure.invalid }
                keys[encryption.url] = key
            }

            var output = Data(count: data.count + kCCBlockSizeAES128)
            var written = 0
            let status = output.withUnsafeMutableBytes { destination in
                key.withUnsafeBytes { keyBytes in
                    encryption.iv.withUnsafeBytes { iv in
                        data.withUnsafeBytes { source in
                            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                    keyBytes.baseAddress, key.count, iv.baseAddress, source.baseAddress, source.count,
                                    destination.baseAddress, destination.count, &written)
                        }
                    }
                }
            }
            guard status == kCCSuccess, written > 0 else {
                throw SourceFailure.remuxFailed("HLS 分片校验失败，请重新获取播放链接")
            }
            output.count = written
            return output
        }

        private func request(_ url: URL, range: Range<Int64>? = nil, limit: Int) async throws -> (Data, HTTPURLResponse) {
            guard redirect.permits(url) else { throw HLSPlaylist.Failure.invalid }
            var request = URLRequest(url: url)
            for (name, value) in headers where !Redirect.isCredential(name) || Redirect.sameOrigin(origin, url) {
                request.setValue(value, forHTTPHeaderField: name)
            }
            if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
            let (temporary, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse else { throw HLSPlaylist.Failure.invalid }
            guard (200..<300).contains(http.statusCode) else {
                throw SourceFailure.http(status: http.statusCode, host: url.host ?? "")
            }
            let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= limit else { throw HLSPlaylist.Failure.invalid }
            if let range {
                guard http.statusCode == 206, range.upperBound - range.lowerBound == Int64(size),
                      let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                      contentRange.hasPrefix("bytes \(range.lowerBound)-\(range.upperBound - 1)/") else {
                    throw HLSPlaylist.Failure.invalid
                }
            } else if http.statusCode == 206 {
                throw HLSPlaylist.Failure.invalid
            }
            return (try Data(contentsOf: temporary), http)
        }
    }

    private final class Redirect: NSObject, URLSessionTaskDelegate, Sendable {
        let origin: URL
        init(origin: URL) { self.origin = origin }

        func permits(_ url: URL) -> Bool {
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  origin.scheme?.lowercased() != "https" || scheme == "https",
                  let host = url.host, url.user == nil, url.password == nil else { return false }
            return !URLGuard.isPrivateOrLocalHost(host) || Self.sameOrigin(origin, url)
        }

        static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
            let scheme = lhs.scheme?.lowercased()
            let port = scheme == "https" ? 443 : 80
            return scheme == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased() &&
                (lhs.port ?? port) == (rhs.port ?? port)
        }

        static func isCredential(_ header: String) -> Bool {
            !["referer", "origin", "user-agent", "accept", "accept-language"].contains(header.lowercased())
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let url = request.url, permits(url) else { completionHandler(nil); return }
            var adjusted = request
            if !Self.sameOrigin(origin, url) {
                for name in (adjusted.allHTTPHeaderFields ?? [:]).keys where Self.isCredential(name) && name != "Range" {
                    adjusted.setValue(nil, forHTTPHeaderField: name)
                }
            }
            completionHandler(adjusted)
        }
    }
}
