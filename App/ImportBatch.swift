import Foundation

struct ImportBatch {
    struct Magnet: Identifiable {
        let id: String
        let link: String
        let name: String?
    }

    struct ED2KFile: Identifiable {
        let id: String
        let name: String
        let size: Int64
        let link: String
    }

    var ed2k: [ED2KFile] = []
    var media: [DetectedLink] = []
    var files: [URL] = []
    var magnets: [Magnet] = []
    var shares: [CloudDrive.Share] = []
    var repositories: [GitHubCatalogLink] = []
    var websites: [URL] = []
    var count: Int { media.count + files.count + magnets.count + shares.count + repositories.count + websites.count + ed2k.count }

    private static let addresses = try! NSRegularExpression(
        pattern: #"(?i)(?:https?://|magnet:\?)[^\s<>"“”「」『』《》【】（）。，、；？！：]+"#
    )
    private static let ed2kFile = try! NSRegularExpression(
        pattern: #"(?i)ed2k://\|file\|([^|\r\n<>\"“”]{1,1024})\|([0-9]{1,19})\|([a-f0-9]{32})\|/"#
    )
    private static let password = try! NSRegularExpression(
        pattern: #"(?i)(?:提取码|取件码|访问码|访问密码|密码|pwd)\s*[:：=]?\s*([a-z0-9]{4,8})(?![a-z0-9])"#
    )

    @MainActor static func identify(_ text: String, detector: LinkDetector = LinkDetector()) -> Self {
        var result = Self()
        // Ignore embedded media domains inside another link's signed query string.
        let input = extractED2K(from: String(text.prefix(65_536)), into: &result)
        let source = input as NSString
        let matches = addresses.matches(in: input, range: NSRange(location: 0, length: source.length))
        var seen: Set<URL> = []
        var magnets: Set<String> = []
        var mediaText: [String] = []
        var textEnd = 0
        for (index, match) in matches.enumerated() {
            if match.range.location > textEnd {
                mediaText.append(source.substring(with: NSRange(location: textEnd, length: match.range.location - textEnd)))
            }
            textEnd = NSMaxRange(match.range)
            let raw = trim(source.substring(with: match.range))
            guard let url = URL(string: raw), url.user == nil, url.password == nil else { continue }
            if url.scheme?.lowercased() == "magnet" {
                guard let parts = URLComponents(string: raw),
                      let hash = parts.queryItems?.first(where: {
                          $0.name.lowercased() == "xt" &&
                          ($0.value?.lowercased().hasPrefix("urn:btih:") == true ||
                           $0.value?.lowercased().hasPrefix("urn:btmh:") == true)
                      })?.value, magnets.insert(hash.lowercased()).inserted else { continue }
                let name = parts.queryItems?.first(where: { $0.name.lowercased() == "dn" })?.value
                result.magnets.append(Magnet(id: hash.lowercased(), link: raw, name: name))
                continue
            }
            guard let host = url.host, !host.isEmpty, seen.insert(url).inserted else { continue }
            if let drive = CloudDrive.provider(for: url) {
                let next = index + 1 < matches.count ? matches[index + 1].range.location : source.length
                let following = source.substring(with: NSRange(location: textEnd, length: min(100, next - textEnd)))
                let preceding = index == 0
                    ? source.substring(with: NSRange(location: max(0, match.range.location - 60),
                                                   length: min(60, match.range.location))) : ""
                let parameter = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
                    ["pwd", "password", "code"].contains($0.name.lowercased())
                }?.value
                result.shares.append(.init(drive: drive, url: url, accessCode: parameter ?? extractCode(from: following) ?? extractCode(from: preceding)))
            } else if let repository = GitHubCatalogLink(url) {
                result.repositories.append(repository)
            } else if detector.classify(url) != nil {
                mediaText.append(raw)
            } else if let direct = DirectDownloader.directURL(from: raw) {
                result.files.append(direct)
            } else {
                result.websites.append(url)
            }
        }
        if textEnd < source.length { mediaText.append(source.substring(from: textEnd)) }
        result.media = detector.detect(in: mediaText.joined(separator: "\n"))
        return result
    }

    private static func extractED2K(from text: String, into result: inout Self) -> String {
        let source = text as NSString
        let matches = ed2kFile.matches(in: text, range: NSRange(location: 0, length: source.length))
        let rest = NSMutableString(string: text)
        var hashes: Set<String> = []
        for match in matches {
            let name = source.substring(with: match.range(at: 1))
            let hash = source.substring(with: match.range(at: 3)).lowercased()
            guard let size = Int64(source.substring(with: match.range(at: 2))), size > 0,
                  hashes.insert(hash).inserted else { continue }
            result.ed2k.append(.init(id: hash, name: name.removingPercentEncoding ?? name, size: size,
                                    link: source.substring(with: match.range)))
        }
        for match in matches.reversed() { rest.replaceCharacters(in: match.range, with: " ") }
        return rest as String
    }

    private static func extractCode(from value: String) -> String? {
        guard let match = password.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let code = Range(match.range(at: 1), in: value) else { return nil }
        return String(value[code])
    }

    private static func trim(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!'"))
        let pairs: [(Character, Character)] = [("(", ")"), ("[", "]"), ("{", "}")]
        for (open, closed) in pairs {
            while text.last == closed && text.filter({ $0 == closed }).count > text.filter({ $0 == open }).count {
                text.removeLast()
            }
        }
        return text
    }
}
