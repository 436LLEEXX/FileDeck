import Foundation
import OSLog

/// 统一日志出口。
///
/// 所有内容在写入前都会经过 `Redactor`，并且以 `.public` 输出的是**已脱敏文本**。
/// 未脱敏的原始数据一律不落日志（连 `.private` 都不用，避免事后被导出）。
enum AppLog {

    private static let subsystem = "com.bilisave.pro"

    static let app = Logger(subsystem: subsystem, category: "app")
    static let detection = Logger(subsystem: subsystem, category: "detection")
    static let network = Logger(subsystem: subsystem, category: "network")
    static let download = Logger(subsystem: subsystem, category: "download")
    static let media = Logger(subsystem: subsystem, category: "media")
    static let auth = Logger(subsystem: subsystem, category: "auth")

    static func info(_ logger: Logger, _ message: @autoclosure () -> String) {
        let text = Redactor.redact(message())
        logger.log(level: .info, "\(text, privacy: .public)")
    }

    static func debug(_ logger: Logger, _ message: @autoclosure () -> String) {
        let text = Redactor.redact(message())
        logger.log(level: .debug, "\(text, privacy: .public)")
    }

    static func error(_ logger: Logger, _ message: @autoclosure () -> String) {
        let text = Redactor.redact(message())
        logger.log(level: .error, "\(text, privacy: .public)")
    }

    /// 网络请求日志：只记录方法、主机、状态码、耗时，不记录完整 URL
    static func request(host: String, path: String, status: Int, milliseconds: Int) {
        let safePath = Redactor.redact(path)
        network.info("\(host, privacy: .public) \(safePath, privacy: .public) -> \(status) (\(milliseconds)ms)")
    }
}
