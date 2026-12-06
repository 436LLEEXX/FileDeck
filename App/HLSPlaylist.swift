import Foundation

enum HLSPlaylist {
    struct Variant {
        let url: URL
        let bandwidth: Int
        let audioGroup: String?
    }

    struct Audio {
        let group: String
        let url: URL?
        let isDefault: Bool
    }

    struct Resource: Equatable {
        let url: URL
        let range: Range<Int64>?
        let encryption: Encryption?
    }

    struct Encryption: Equatable {
        let url: URL
        let iv: Data
    }

    struct Segment {
        let initialization: Resource?
        let resource: Resource
        let duration: Double
    }

    case master([Variant], [Audio])
    case media([Segment])

    enum Failure: LocalizedError {
        case invalid, live, unsupported, protected

        var errorDescription: String? {
            switch self {
            case .invalid: "HLS 播放清单格式无效或已过期"
            case .live: "该 HLS 清单仍在直播，请使用已结束的回放链接"
            case .unsupported: "该 HLS 清单使用当前分片下载器不支持的布局"
            case .protected: "此 HLS 视频使用受保护的加密格式"
            }
        }
    }

    static func parse(_ data: Data, base: URL) throws -> Self {
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalid }
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.first == "#EXTM3U" else { throw Failure.invalid }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
            var variants: [Variant] = []
            var audio: [Audio] = []
            var attributes: [String: String]?
            for line in lines {
                if line.hasPrefix("#EXT-X-MEDIA:") {
                    let values = Self.attributes(line)
                    if values["TYPE"] == "AUDIO", let group = values["GROUP-ID"] {
                        let address = try values["URI"].map { try resourceURL($0, base: base) }
                        audio.append(Audio(group: group, url: address, isDefault: values["DEFAULT"] == "YES"))
                    }
                } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    attributes = Self.attributes(line)
                } else if !line.hasPrefix("#"), let values = attributes {
                    variants.append(Variant(url: try resourceURL(line, base: base),
                                            bandwidth: Int(values["BANDWIDTH"] ?? "") ?? 0,
                                            audioGroup: values["AUDIO"]))
                    attributes = nil
                }
            }
            guard !variants.isEmpty else { throw Failure.invalid }
            return .master(variants.sorted { $0.bandwidth > $1.bandwidth }, audio)
        }

        var segments: [Segment] = []
        var duration: Double?
        var sequence: UInt64 = 0
        var key: (url: URL, iv: Data?)?
        var initialization: Resource?
        var byteRange: String?
        var finished = false
        for line in lines.dropFirst() {
            if line == "#EXT-X-ENDLIST" {
                finished = true
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                guard let value = UInt64(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) else { throw Failure.invalid }
                sequence = value
            } else if line.hasPrefix("#EXTINF:") {
                guard let value = Double(line.dropFirst("#EXTINF:".count).prefix { $0 != "," }),
                      value.isFinite, value >= 0 else { throw Failure.invalid }
                duration = value
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let values = attributes(line)
                switch values["METHOD"] {
                case "NONE":
                    key = nil
                case "AES-128" where values["KEYFORMAT"] == nil || values["KEYFORMAT"] == "identity":
                    guard let path = values["URI"] else { throw Failure.invalid }
                    key = (try resourceURL(path, base: base), try values["IV"].map(parseIV))
                default:
                    throw Failure.protected
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let values = attributes(line)
                guard let path = values["URI"] else { throw Failure.invalid }
                let url = try resourceURL(path, base: base)
                let range = try values["BYTERANGE"].map { try parseRange($0, previous: nil, url: url) }
                var encryption: Encryption?
                if let key {
                    guard let iv = key.iv else { throw Failure.invalid }
                    encryption = Encryption(url: key.url, iv: iv)
                }
                initialization = Resource(url: url, range: range, encryption: encryption)
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                byteRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if line == "#EXT-X-GAP" || line == "#EXT-X-DISCONTINUITY" {
                throw Failure.unsupported
            } else if !line.hasPrefix("#") {
                guard let value = duration, segments.count < 200_000, sequence < UInt64.max else { throw Failure.invalid }
                let url = try resourceURL(line, base: base)
                let range = try byteRange.map { try parseRange($0, previous: segments.last?.resource, url: url) }
                let encryption = key.map { Encryption(url: $0.url, iv: $0.iv ?? sequenceIV(sequence)) }
                segments.append(Segment(initialization: initialization,
                                        resource: Resource(url: url, range: range, encryption: encryption), duration: value))
                sequence += 1
                duration = nil
                byteRange = nil
            }
        }
        guard finished else { throw Failure.live }
        guard !segments.isEmpty, segments.allSatisfy({ $0.initialization == segments[0].initialization }) else {
            throw Failure.unsupported
        }
        return .media(segments)
    }

    private static func resourceURL(_ path: String, base: URL) throws -> URL {
        guard !path.isEmpty, !path.contains("{"), let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw Failure.invalid
        }
        return url
    }

    private static func attributes(_ line: String) -> [String: String] {
        var remainder = line.drop { $0 != ":" }.dropFirst()
        var values: [String: String] = [:]
        while !remainder.isEmpty, let equals = remainder.firstIndex(of: "=") {
            let name = String(remainder[..<equals]).trimmingCharacters(in: .whitespaces)
            remainder = remainder[remainder.index(after: equals)...]
            let value: Substring
            if remainder.first == "\"" {
                remainder = remainder.dropFirst()
                value = remainder.prefix { $0 != "\"" }
                remainder = remainder.dropFirst(value.count + 1)
            } else {
                value = remainder.prefix { $0 != "," }
                remainder = remainder.dropFirst(value.count)
            }
            values[name] = String(value)
            remainder = remainder.drop { $0 == "," || $0.isWhitespace }
        }
        return values
    }

    private static func parseRange(_ string: String, previous: Resource?, url: URL) throws -> Range<Int64> {
        let values = string.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(values.count), let length = Int64(values[0]), length > 0 else { throw Failure.invalid }
        let start = values.count == 2 ? Int64(values[1]) : (previous?.url == url ? previous?.range?.upperBound : nil)
        guard let start, start >= 0, start <= Int64.max - length else { throw Failure.invalid }
        return start..<(start + length)
    }

    private static func sequenceIV(_ value: UInt64) -> Data {
        var bigEndian = value.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data(repeating: 0, count: 8) + Data($0) }
    }

    private static func parseIV(_ raw: String) throws -> Data {
        guard raw.lowercased().hasPrefix("0x") else { throw Failure.invalid }
        let hex = Array(raw.dropFirst(2).utf8)
        guard (1...32).contains(hex.count) else { throw Failure.invalid }
        let padded = Array(repeating: UInt8(48), count: 32 - hex.count) + hex
        var output = Data()
        for index in stride(from: 0, to: 32, by: 2) {
            guard let value = UInt8(String(decoding: padded[index..<(index + 2)], as: UTF8.self), radix: 16) else {
                throw Failure.invalid
            }
            output.append(value)
        }
        return output
    }
}
