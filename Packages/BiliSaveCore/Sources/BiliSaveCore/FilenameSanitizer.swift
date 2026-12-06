import Foundation

/// 文件名生成与清洗。
///
/// 命名规则：`{平台}-{作者}-{标题}-{视频ID}-{清晰度}.{ext}`
/// 处理点：非法字符、控制字符、空白折叠、超长截断（按 UTF-8 字节，考虑 APFS 255 字节上限）、
/// 重名冲突（追加 ` (2)`）。中文标题原样保留。
public enum FilenameSanitizer {

    /// 留出余量，避免 APFS/NAS 上超限
    public static let maxTotalBytes = 200
    public static let maxComponentCharacters = 48

    private static let illegalCharacters = CharacterSet(charactersIn: "/\\:*?\"<>|\0")

    public static func make(
        platform: Platform,
        author: String?,
        title: String?,
        contentId: String?,
        quality: String?,
        fileExtension: String = "mp4"
    ) -> String {
        let authorPart = sanitizeComponent(author ?? "")
        let titleRaw = sanitizeComponent(title ?? "")
        let titlePart = titleRaw.isEmpty ? "untitled" : titleRaw
        let idPart = sanitizeComponent(contentId ?? "")
        let qualityPart = sanitizeComponent(quality ?? "")

        var components: [String] = [platform.fileTag]
        if !authorPart.isEmpty { components.append(authorPart) }
        components.append(titlePart)
        if !idPart.isEmpty { components.append(idPart) }
        if !qualityPart.isEmpty { components.append(qualityPart) }

        var base = components.joined(separator: "-")
        base = collapseWhitespace(base)

        let ext = normalizedExtension(fileExtension)
        let budget = maxTotalBytes - (ext.utf8.count + 1)
        base = truncateToUTF8Bytes(base, limit: max(24, budget))
        if base.isEmpty { base = platform.fileTag + "-untitled" }

        return base + "." + ext
    }

    public static func sanitizeComponent(_ raw: String, maxCharacters: Int = maxComponentCharacters) -> String {
        guard !raw.isEmpty else { return "" }

        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if illegalCharacters.contains(scalar) {
                scalars.append(" ")
                continue
            }
            if CharacterSet.newlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) {
                scalars.append(" ")
                continue
            }
            if CharacterSet.whitespaces.contains(scalar) {
                scalars.append(" ")
                continue
            }
            scalars.append(scalar)
        }

        var text = String(scalars)
        text = collapseWhitespace(text)
        // 去掉首尾的点和空格（macOS/Windows 都不喜欢）
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if text.count > maxCharacters {
            text = String(text.prefix(maxCharacters)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        }
        return text
    }

    /// 重名冲突处理：`标题.mp4` → `标题 (2).mp4`
    public static func uniquify(_ filename: String, existingLowercased: Set<String>) -> String {
        let ns = filename as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        guard existingLowercased.contains(filename.lowercased()) else { return filename }

        var counter = 2
        while counter < 10_000 {
            let candidate = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            if !existingLowercased.contains(candidate.lowercased()) {
                return candidate
            }
            counter += 1
        }
        return "\(base)-\(UUID().uuidString.prefix(6)).\(ext)"
    }

    public static func normalizedExtension(_ raw: String) -> String {
        var ext = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if ext.isEmpty { ext = "mp4" }
        if ext == "jpeg" { ext = "jpg" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        if ext.unicodeScalars.contains(where: { !allowed.contains($0) }) { return "mp4" }
        return ext
    }

    // MARK: - Helpers

    private static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        var lastWasSpace = false
        for ch in text {
            if ch == " " {
                if !lastWasSpace { result.append(ch) }
                lastWasSpace = true
            } else {
                result.append(ch)
                lastWasSpace = false
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func truncateToUTF8Bytes(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = text
        while !result.isEmpty && result.utf8.count > limit {
            result.removeLast()
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
    }
}
