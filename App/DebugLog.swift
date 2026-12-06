import Foundation

/// 调试输出：直接追加到 `Documents/diag.log`。
///
/// 踩过的坑：
/// - `print` 走 stdout，iOS 上是块缓冲，进程被终止时最后一段会丢；
/// - `FileHandle.standardError.write` 在真机 + `devicectl --console` 下也收不到
///   （只有 Rust 侧的 eprintln 能到）。
/// 所以改成写文件，调试时用 devicectl copy from 拉下来看，最可靠。
func dlog(_ message: String) {
    let line = "[diag] " + message + "\n"
    guard let data = line.data(using: .utf8) else { return }

    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("diag.log")

    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(data)
    } else {
        try? data.write(to: url)
    }
}
