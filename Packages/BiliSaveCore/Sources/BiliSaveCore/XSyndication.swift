import Foundation

/// X（Twitter）公开嵌入接口的辅助逻辑。
///
/// X 的 `tweet-result` 接口要求一个由推文 ID 推导出的 `token`，
/// 算法来自其嵌入组件的公开实现：
/// `((id / 1e15) * PI).toString(36)` 后去掉所有 `0` 和小数点。
///
/// 不带 token 时接口仍返回 200，但 `mediaDetails` 为空——所以这个函数算错，
/// 表现就是「页面能打开但没有视频」，很难排查。
public enum XSyndication {

    /// 复刻 JavaScript `Number.prototype.toString(36)`
    public static func token(for tweetID: String) -> String {
        guard let value = Double(tweetID), value > 0 else { return "" }

        let scaled = (value / 1_000_000_000_000_000.0) * Double.pi
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")

        var integerPart = scaled.rounded(.down)
        var fractionPart = scaled - integerPart

        var integerDigits = ""
        if integerPart == 0 {
            integerDigits = "0"
        } else {
            while integerPart >= 1 {
                let remainder = Int(integerPart.truncatingRemainder(dividingBy: 36))
                integerDigits = String(alphabet[remainder]) + integerDigits
                integerPart = (integerPart / 36).rounded(.down)
            }
        }

        var fractionDigits = ""
        var iterations = 0
        while fractionPart > 0 && iterations < 30 {
            fractionPart *= 36
            let digit = Int(fractionPart.rounded(.down))
            fractionDigits.append(alphabet[digit])
            fractionPart -= Double(digit)
            iterations += 1
        }

        return (integerDigits + fractionDigits).replacingOccurrences(of: "0", with: "")
    }

    /// 从 `.../vid/avc1/720x1280/xxx.mp4` 解析出宽高。
    /// X 的命名是「宽x高」，注意不是反过来。
    public static func resolution(from url: URL) -> (width: Int, height: Int)? {
        let path = url.path
        guard let regex = try? NSRegularExpression(pattern: "/(\\d{2,5})x(\\d{2,5})/") else {
            return nil
        }
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        guard let match = regex.firstMatch(in: path, options: [], range: range),
              match.numberOfRanges > 2,
              let widthRange = Range(match.range(at: 1), in: path),
              let heightRange = Range(match.range(at: 2), in: path),
              let width = Int(path[widthRange]),
              let height = Int(path[heightRange]) else {
            return nil
        }
        return (width, height)
    }

    /// 推文文本 → 文件名友好的标题（取第一句，去掉换行与多余空白）
    public static func title(from text: String, tweetID: String) -> String {
        // X 会自动把正文里的外链改写成 t.co 短链，它对文件名毫无信息量，
        // 而且经常占满标题（一条只有图 + 短链的推文，标题就成了「₊✧⁺ https://t.co/xxx」）。
        // 短链剔掉，装饰符号保留 —— 那是作者原本的表达。
        let withoutShortLinks = text.replacingOccurrences(
            of: "https?://t\\.co/\\S+",
            with: " ",
            options: .regularExpression
        )
        let flattened = withoutShortLinks
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flattened.isEmpty else { return "X 推文 \(tweetID)" }

        let collapsed = flattened.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard collapsed.count > 60 else { return collapsed }
        return String(collapsed.prefix(60)) + "…"
    }
}
