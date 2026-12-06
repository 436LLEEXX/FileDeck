import Foundation
import UniformTypeIdentifiers
import Darwin

enum ArchiveFormat: String, CaseIterable, Identifiable, Sendable {
    case zip, sevenZip = "7z", tar, tarGzip = "tar.gz"

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }

    fileprivate func configure(_ writer: OpaquePointer) throws {
        let status = switch self {
        case .zip: fd_archive_write_set_format_zip(writer)
        case .sevenZip: fd_archive_write_set_format_7zip(writer)
        case .tar, .tarGzip: fd_archive_write_set_format_pax_restricted(writer)
        }
        try ArchiveTool.check(status, writer)
        if self == .tarGzip { try ArchiveTool.check(fd_archive_write_add_filter_gzip(writer), writer) }
    }
}

enum ArchiveTool {
    private static let containers = ["tar.bz2", "tar.gz", "tar.xz", "tar.zst",
                                     "tbz2", "tbz", "tgz", "txz", "tzst", "zipx", "zip", "7z", "rar", "tar", "cpio", "xar"]
    private static let standalone = ["gz", "bz2", "xz", "zst"]
    private static let regular: UInt32 = 0o100000
    private static let directory: UInt32 = 0o040000

    static var contentTypes: [UTType] {
        [.zip] + (containers + standalone).filter { !$0.contains(".") }.compactMap { UTType(filenameExtension: $0) }
    }

    static func suffix(_ url: URL) -> String? {
        (containers + standalone).first { url.lastPathComponent.lowercased().hasSuffix("." + $0) }
    }

    static func stem(_ url: URL) -> String {
        guard let suffix = suffix(url) else { return url.deletingPathExtension().lastPathComponent }
        let name = String(url.lastPathComponent.dropLast(suffix.count + 1))
        return name.isEmpty ? "文件" : name
    }

    static func extract(_ source: URL, into root: URL, password: String) throws -> [URL] {
        try withUTF8Locale { try extractArchive(source, into: root, password: password) }
    }

    private static func extractArchive(_ source: URL, into root: URL, password: String) throws -> [URL] {
        guard let suffix = suffix(source), let reader = fd_archive_read_new() else { throw failure("无法打开压缩包") }
        defer { _ = fd_archive_read_free(reader) }
        _ = fd_archive_read_support_filter_all(reader)
        _ = fd_archive_read_support_format_all(reader)
        if standalone.contains(suffix) { try check(fd_archive_read_support_format_raw(reader), reader) }
        if !password.isEmpty { try check(fd_archive_read_add_passphrase(reader, password), reader) }
        try check(fd_archive_read_open_filename(reader, source.path, 128 * 1024), reader)

        let fm = FileManager.default
        var files = [URL]()
        var entry: OpaquePointer?
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        while true {
            let status = fd_archive_read_next_header(reader, &entry)
            if status == 1 { break }
            try check(status, reader)
            guard let entry else { throw failure("压缩包目录损坏") }
            let kind = UInt32(fd_archive_entry_filetype(entry))
            guard fd_archive_entry_hardlink(entry) == nil, kind == regular || kind == directory else {
                throw failure("压缩包含有链接或特殊文件")
            }
            let path: String
            if fd_archive_format(reader) == 0x90000 { // ARCHIVE_FORMAT_RAW
                path = stem(source)
            } else if let name = fd_archive_entry_pathname_utf8(entry) ?? fd_archive_entry_pathname(entry),
                      let decoded = String(validatingCString: name) {
                path = decoded
            } else {
                throw failure("压缩包内有无法识别的文件名")
            }
            guard let output = safeTarget(path, under: root, isDirectory: kind == directory) else {
                throw failure("压缩包内有无效路径")
            }
            if kind == directory {
                try fm.createDirectory(at: output, withIntermediateDirectories: true)
                continue
            }

            guard !fm.fileExists(atPath: output.path) else { throw failure("压缩包内有重名文件") }
            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: output.path, contents: nil) else { throw failure("无法写入解压结果") }
            let file = try FileHandle(forWritingTo: output)
            defer { try? file.close() }
            while true {
                let count = buffer.withUnsafeMutableBytes { fd_archive_read_data(reader, $0.baseAddress, $0.count) }
                if count == 0 { break }
                guard count > 0 else { throw diagnostic(reader) }
                try buffer.withUnsafeBytes { try file.write(contentsOf: Data($0.prefix(count))) }
            }
            try file.close()
            files.append(output)
        }
        return files
    }

    static func compress(_ inputs: [URL], to output: URL, format: ArchiveFormat,
                         progress: (Double) -> Void) throws -> URL {
        try withUTF8Locale { try writeArchive(inputs, to: output, format: format, progress: progress) }
    }

    private static func writeArchive(_ inputs: [URL], to output: URL, format: ArchiveFormat,
                                     progress: (Double) -> Void) throws -> URL {
        guard let writer = fd_archive_write_new() else { throw failure("无法创建压缩包") }
        defer { _ = fd_archive_write_free(writer) }
        try format.configure(writer)
        try check(fd_archive_write_open_filename(writer, output.path), writer)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var used = Set<String>()

        for (index, input) in inputs.enumerated() {
            let base = input.lastPathComponent
            var name = base
            var duplicate = 2
            while !used.insert(name.precomposedStringWithCanonicalMapping.lowercased()).inserted {
                name = "\(duplicate)-\(base)"
                duplicate += 1
            }
            let info = try input.resourceValues(forKeys: keys)
            try append(input, name: name, info: info, to: writer)
            if info.isDirectory == true {
                var scanError: Error?
                guard let enumerator = FileManager.default.enumerator(
                    at: input, includingPropertiesForKeys: Array(keys), options: [],
                    errorHandler: { _, error in scanError = error; return false }
                ) else { throw failure("无法读取文件夹") }
                let prefix = input.standardizedFileURL.path + "/"
                for case let child as URL in enumerator {
                    let path = child.standardizedFileURL.path
                    guard path.hasPrefix(prefix) else { throw failure("文件夹路径无法读取") }
                    try append(child, name: name + "/" + path.dropFirst(prefix.count),
                               info: child.resourceValues(forKeys: keys), to: writer)
                }
                if let scanError { throw scanError }
            }
            progress(Double(index + 1) / Double(inputs.count))
        }
        try check(fd_archive_write_close(writer), writer)
        return output
    }

    private static func append(_ url: URL, name: String, info: URLResourceValues, to writer: OpaquePointer) throws {
        guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true,
              let entry = fd_archive_entry_new() else {
            throw failure("无法打包链接或特殊文件")
        }
        defer { fd_archive_entry_free(entry) }
        let folder = info.isDirectory == true
        fd_archive_entry_set_pathname_utf8(entry, name)
        fd_archive_entry_set_filetype(entry, folder ? directory : regular)
        fd_archive_entry_set_perm(entry, folder ? 0o755 : 0o644)
        fd_archive_entry_set_size(entry, folder ? 0 : Int64(info.fileSize ?? 0))
        try check(fd_archive_write_header(writer, entry), writer)
        if !folder {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            while let data = try file.read(upToCount: 128 * 1024), !data.isEmpty {
                let count = data.withUnsafeBytes { fd_archive_write_data(writer, $0.baseAddress, $0.count) }
                guard count == data.count else { throw diagnostic(writer) }
            }
        }
        try check(fd_archive_write_finish_entry(writer), writer)
    }

    private static func safeTarget(_ path: String, under root: URL, isDirectory: Bool) -> URL? {
        let name = path.replacingOccurrences(of: "\\", with: "/")
        guard !name.hasPrefix("/") else { return nil }
        let parts = name.split(separator: "/").filter { $0 != "." }
        guard !parts.contains(".."), parts.first?.contains(":") != true else { return nil }
        return parts.isEmpty ? (isDirectory ? root : nil) :
            parts.reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    fileprivate static func check(_ status: Int32, _ archive: OpaquePointer) throws {
        guard status == 0 else { throw diagnostic(archive) }
    }

    private static func diagnostic(_ archive: OpaquePointer) -> Error {
        let message = fd_archive_error_string(archive).map { String(cString: $0) } ?? "压缩包无法读取或写入"
        if message.localizedCaseInsensitiveContains("passphrase") || message.localizedCaseInsensitiveContains("encrypted") {
            return failure("压缩包需要正确密码，或使用了当前引擎不支持的加密方式")
        }
        return failure(message)
    }

    private static func failure(_ message: String) -> Error { MediaToolkit.ToolError.failed(message) }

    /// libarchive converts some names through the current C locale. Keep this change on the worker thread.
    private static func withUTF8Locale<T>(_ perform: () throws -> T) rethrows -> T {
        guard let utf8 = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil) else { return try perform() }
        let previous = uselocale(utf8)
        defer {
            uselocale(previous)
            freelocale(utf8)
        }
        return try perform()
    }
}
