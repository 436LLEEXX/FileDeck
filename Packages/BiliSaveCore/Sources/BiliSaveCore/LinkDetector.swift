import Foundation

/// 从任意分享文案 / URL 中识别平台链接。
///
/// 关键设计：**完全离线**。识别阶段不访问网络，短链也只标记为「待展开」。
/// 主机匹配采用「长规则优先 + 区间占用」策略，保证：
///   - `v.douyin.com` 优先于 `douyin.com`
///   - `notx.com` 不会被 `x.com` 规则误命中
public struct LinkDetector: Sendable {

    public struct Options: Sendable {
        /// 文案里没有 URL、只有裸 BV 号时，是否还原成 B 站链接
        public var allowBareBilibiliID: Bool
        /// 单次最多返回多少条，避免长文案刷屏
        public var maxLinks: Int

        public init(allowBareBilibiliID: Bool = true, maxLinks: Int = 8) {
            self.allowBareBilibiliID = allowBareBilibiliID
            self.maxLinks = maxLinks
        }
    }

    private struct HostRule {
        let platform: Platform
        let host: String
        let isShort: Bool
    }

    /// 已按 host 长度降序排列（长规则优先）。
    /// 规则直接来自 `Platform.hostSpecs`，与 URL 白名单共用同一份数据，避免两处漂移。
    private static let rules: [HostRule] = {
        Platform.allCases
            .flatMap { platform in
                platform.hostSpecs.map {
                    HostRule(platform: platform, host: $0.host, isShort: $0.isShortLink)
                }
            }
            .enumerated()
            .sorted { lhs, rhs in
                if lhs.element.host.count != rhs.element.host.count {
                    return lhs.element.host.count > rhs.element.host.count
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }()

    public let options: Options

    public init(options: Options = Options()) {
        self.options = options
    }

    // MARK: - Public API

    public func detect(in text: String) -> [DetectedLink] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let chars = Array(trimmed)
        let count = chars.count
        var occupied = [Bool](repeating: false, count: count)
        var collected: [(position: Int, link: DetectedLink)] = []
        var seenKeys = Set<String>()

        for rule in Self.rules {
            let hostChars = Array(rule.host)
            var cursor = 0
            while cursor + hostChars.count <= count {
                guard Self.matches(chars, at: cursor, hostChars) else {
                    cursor += 1
                    continue
                }

                // 向左扩展成完整主机名（www. / m. / v. 等子域）
                var hostStart = cursor
                while hostStart > 0, Self.isHostChar(chars[hostStart - 1]) {
                    hostStart -= 1
                }
                // 向右扩展主机名剩余部分
                var hostEnd = cursor + hostChars.count
                while hostEnd < count, Self.isHostChar(chars[hostEnd]) {
                    hostEnd += 1
                }

                let host = String(chars[hostStart..<hostEnd]).lowercased()
                guard HostMatcher.matches(host, domain: rule.host) else {
                    cursor += 1
                    continue
                }
                guard !Self.hasOverlap(occupied, from: hostStart, to: hostEnd) else {
                    cursor = hostEnd
                    continue
                }

                // 消费 URL 路径 / 查询（白名单字符，中文自然会截断）
                var pathEnd = hostEnd
                while pathEnd < count, Self.isURLChar(chars[pathEnd]) {
                    pathEnd += 1
                }

                var urlStart = hostStart
                if hostStart >= 8, Self.matchesLowercased(chars, endingAt: hostStart, literal: "https://") {
                    urlStart = hostStart - 8
                } else if hostStart >= 7, Self.matchesLowercased(chars, endingAt: hostStart, literal: "http://") {
                    urlStart = hostStart - 7
                }

                var urlEnd = pathEnd
                while urlEnd > hostEnd, Self.isTrailingJunk(chars[urlEnd - 1]) {
                    urlEnd -= 1
                }

                let raw = String(chars[urlStart..<urlEnd])
                let hasScheme = raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://")
                guard let parsed = URL(string: hasScheme ? raw : "https://" + raw),
                      let parsedHost = parsed.host, !parsedHost.isEmpty else {
                    cursor = hostEnd
                    continue
                }

                let canonical = URLNormalizer.canonicalize(parsed, for: rule.platform)
                guard rule.platform != .wechatChannels || WeChatShare(canonical) != nil else {
                    cursor = max(urlEnd, hostEnd)
                    continue
                }
                let dedupKey = URLNormalizer.dedupKey(canonical)
                guard !seenKeys.contains(dedupKey) else {
                    cursor = hostEnd
                    continue
                }

                let contentId = ContentIDExtractor.extract(from: canonical, platform: rule.platform)
                let confidence: Double = {
                    if rule.isShort { return contentId == nil ? 0.95 : 1.0 }
                    return contentId == nil ? 0.82 : 1.0
                }()

                let snippet = Self.snippet(chars: chars, around: urlStart..<urlEnd)
                let link = DetectedLink(
                    platform: rule.platform,
                    url: canonical,
                    contentId: contentId,
                    isShortLink: rule.isShort,
                    confidence: confidence,
                    matchedHost: host,
                    snippet: snippet
                )

                seenKeys.insert(dedupKey)
                collected.append((urlStart, link))
                for idx in urlStart..<max(urlEnd, hostEnd) where idx < count {
                    occupied[idx] = true
                }

                cursor = max(urlEnd, hostEnd)
            }
        }

        if options.allowBareBilibiliID,
           !collected.contains(where: { $0.link.platform == .bilibili }),
           let bare = Self.firstBareBVID(in: trimmed) {
            let url = URL(string: "https://www.bilibili.com/video/\(bare)")!
            collected.append((0, DetectedLink(
                platform: .bilibili,
                url: url,
                contentId: bare,
                isShortLink: false,
                confidence: 0.7,
                matchedHost: "bilibili.com",
                snippet: Redactor.redact("检测到裸视频号 \(bare)")
            )))
        }

        return collected
            .sorted { $0.position < $1.position }
            .prefix(options.maxLinks)
            .map(\.link)
    }

    /// 单条快速识别
    public func detectFirst(in text: String) -> DetectedLink? {
        detect(in: text).first
    }

    /// 仅做平台归类（不解析 contentId），用于 URL 直接导入
    public func classify(_ url: URL) -> Platform? {
        guard let host = url.host else { return nil }
        for rule in Self.rules where HostMatcher.matches(host, domain: rule.host) {
            if rule.platform == .wechatChannels && WeChatShare(url) == nil { continue }
            return rule.platform
        }
        return nil
    }

    // MARK: - 字符工具

    private static func matches(_ chars: [Character], at index: Int, _ literal: [Character]) -> Bool {
        guard index >= 0, index + literal.count <= chars.count else { return false }
        for offset in 0..<literal.count {
            guard chars[index + offset].lowercased() == literal[offset].lowercased() else { return false }
        }
        return true
    }

    private static func matchesLowercased(_ chars: [Character], endingAt end: Int, literal: String) -> Bool {
        let literalChars = Array(literal)
        let start = end - literalChars.count
        guard start >= 0 else { return false }
        for offset in 0..<literalChars.count {
            if String(chars[start + offset]).lowercased() != String(literalChars[offset]) { return false }
        }
        return true
    }

    private static func isHostChar(_ c: Character) -> Bool {
        guard c.isASCII else { return false }
        return c.isLetter || c.isNumber || c == "-" || c == "."
    }

    private static let urlCharSet = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/?#[]@!$&'()*+,;=%")

    private static func isURLChar(_ c: Character) -> Bool {
        guard c.isASCII, let scalar = c.unicodeScalars.first else { return false }
        return urlCharSet.contains(scalar)
    }

    private static let trailingJunk: Set<Character> = [
        ")", "]", "}", ".", ",", ";", ":", "!", "'", "\"",
        "，", "。", "！", "？", "；", "：", "、", "）", "】", "》", "」", "』", "…"
    ]

    private static func isTrailingJunk(_ c: Character) -> Bool {
        trailingJunk.contains(c)
    }

    private static func hasOverlap(_ flags: [Bool], from: Int, to: Int) -> Bool {
        guard from < to, from >= 0 else { return false }
        for idx in from..<min(to, flags.count) where flags[idx] { return true }
        return false
    }

    /// 提取脱敏后的上下文片段，最多 60 字
    private static func snippet(chars: [Character], around range: Range<Int>) -> String {
        let lower = max(0, range.lowerBound - 18)
        let upper = min(chars.count, range.upperBound + 18)
        var text = String(chars[lower..<upper])
        text = text.replacingOccurrences(of: "\n", with: " ")
        if lower > 0 { text = "…" + text }
        if upper < chars.count { text += "…" }
        guard text.count > 80 else { return Redactor.redact(text) }
        let head = String(text.prefix(40))
        let tail = String(text.suffix(30))
        return Redactor.redact(head + "…" + tail)
    }

    /// 裸 BV 号：前后不能是字母数字
    private static func firstBareBVID(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "(?<![0-9A-Za-z])(BV[0-9A-Za-z]{10})(?![0-9A-Za-z])") else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }
}
