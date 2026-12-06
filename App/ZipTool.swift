import Foundation

/// ZIP 压缩 / 解压。
///
/// 直接按 PKZIP 规范读写，压缩算法用 zlib 的 **raw deflate**（`-MAX_WBITS`）。
/// 不引 libarchive：iOS SDK 只在 `/usr/lib` 放了 .tbd，没暴露 `archive.h`，
/// 硬接反而比按规范自己写更难维护（而且我们要的只是 store + deflate 两种方法）。
///
/// **支持**：store / deflate、UTF-8 文件名、目录条目。
/// **不支持**（会明确报错，不静默产出坏包）：ZIP64（>4GB）、加密包、7z、rar。
enum ZipTool {

    enum ZipError: LocalizedError {
        case badArchive(String)
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .badArchive(let text): return "压缩包读不了：\(text)"
            case .unsupported(let text): return text
            }
        }
    }

    // MARK: - 解压

    /// 解开 zip 到指定目录，返回所有产物 URL
    @discardableResult
    static func extract(
        _ archiveURL: URL,
        to directory: URL,
        progress: ((Double) -> Void)? = nil
    ) throws -> [URL] {
        let data = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        let entries = try readCentralDirectory(data)

        guard !entries.isEmpty else {
            throw ZipError.badArchive("没有可解出的文件（可能是空包或加密包）")
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var outputs: [URL] = []

        for (index, entry) in entries.enumerated() {
            let safeName = sanitize(entry.name)
            guard !safeName.isEmpty else { continue }
            let destination = directory.appendingPathComponent(safeName)
            let root = directory.resolvingSymlinksInPath().standardizedFileURL.path
            let address = destination.resolvingSymlinksInPath().standardizedFileURL.path
            guard address.hasPrefix(root + "/") else {
                throw ZipError.badArchive("目录超出解压位置")
            }
            if entry.name.hasSuffix("/") {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                continue
            }

            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw ZipError.badArchive("压缩包内有重名文件：\(safeName)")
            }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let payload = try rawEntryData(data, entry: entry)
            let fileData: Data
            switch entry.method {
            case 0:
                fileData = payload
            case 8:
                fileData = try inflate(payload, expectedSize: Int(entry.uncompressedSize))
            default:
                throw ZipError.unsupported("用了不支持的压缩方法 \(entry.method)（只支持 store / deflate）")
            }

            guard fileData.count == Int(entry.uncompressedSize) else {
                throw ZipError.badArchive("\(entry.name) 的实际大小与目录不符")
            }
            // CRC 校验：对不上说明包坏了，宁可报错也不给坏文件
            let actual = fileData.withUnsafeBytes { UInt32(truncatingIfNeeded: crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(fileData.count))) }
            guard actual == entry.crc else {
                throw ZipError.badArchive("\(entry.name) 校验失败（CRC 对不上，包可能损坏）")
            }

            try fileData.write(to: destination, options: .atomic)
            outputs.append(destination)
            progress?(Double(index + 1) / Double(entries.count))
        }

        progress?(1)
        return outputs
    }

    // MARK: - 压缩

    /// 把若干文件/目录打成一个 zip
    @discardableResult
    static func compress(
        _ urls: [URL],
        to destination: URL,
        progress: ((Double) -> Void)? = nil
    ) throws -> URL {
        // 先把所有文件展开成 (相对路径, 绝对路径) 列表
        var files: [(path: String, url: URL)] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let base = url.lastPathComponent
                guard let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for case let child as URL in enumerator {
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
                    if values?.isDirectory == true { continue }
                    let relative = base + "/" + child.path.replacingOccurrences(of: url.path + "/", with: "")
                    files.append((relative, child))
                }
            } else {
                files.append((url.lastPathComponent, url))
            }
        }

        guard !files.isEmpty else { throw ZipError.badArchive("没有可压缩的文件") }

        try? FileManager.default.removeItem(at: destination)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: destination.path) else {
            throw ZipError.badArchive("无法写入 \(destination.lastPathComponent)")
        }
        defer { try? handle.close() }

        var offset: UInt32 = 0
        var central: [CentralEntry] = []
        let (dosTime, dosDate) = dosTimestamp(Date())

        for (index, file) in files.enumerated() {
            let raw = try Data(contentsOf: file.url, options: .mappedIfSafe)
            let nameData = Data(file.path.utf8)
            let compressed = try deflate(raw)
            // 压不动就存原文（图片/视频本来就压过了，deflate 反而更大）
            let useRaw = compressed.count >= raw.count
            let payload = useRaw ? raw : compressed
            let method: UInt16 = useRaw ? 0 : 8
            let crc = raw.withUnsafeBytes { UInt32(truncatingIfNeeded: crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count))) }

            var header = Data()
            header.append(uint32: 0x0403_4b50)          // local file header
            header.append(uint16: 20)                    // version needed
            header.append(uint16: 0x0800)                // flag: UTF-8 文件名
            header.append(uint16: method)
            header.append(uint16: dosTime)
            header.append(uint16: dosDate)
            header.append(uint32: crc)
            header.append(uint32: UInt32(payload.count))
            header.append(uint32: UInt32(raw.count))
            header.append(uint16: UInt16(nameData.count))
            header.append(uint16: 0)                     // extra length
            header.append(nameData)

            handle.write(header)
            handle.write(payload)

            central.append(CentralEntry(
                name: file.path,
                method: method,
                crc: crc,
                compressedSize: UInt32(payload.count),
                uncompressedSize: UInt32(raw.count),
                localOffset: offset,
                dosTime: dosTime,
                dosDate: dosDate
            ))
            offset += UInt32(header.count + payload.count)
            progress?(Double(index + 1) / Double(files.count) * 0.9)
        }

        // 中央目录
        let centralStart = offset
        for entry in central {
            let nameData = Data(entry.name.utf8)
            var header = Data()
            header.append(uint32: 0x0201_4b50)          // central directory header
            header.append(uint16: 20)                    // version made by
            header.append(uint16: 20)                    // version needed
            header.append(uint16: 0x0800)                // UTF-8
            header.append(uint16: entry.method)
            header.append(uint16: entry.dosTime)
            header.append(uint16: entry.dosDate)
            header.append(uint32: entry.crc)
            header.append(uint32: entry.compressedSize)
            header.append(uint32: entry.uncompressedSize)
            header.append(uint16: UInt16(nameData.count))
            header.append(uint16: 0)                     // extra
            header.append(uint16: 0)                     // comment
            header.append(uint16: 0)                     // disk start
            header.append(uint16: 0)                     // internal attrs
            header.append(uint32: 0)                     // external attrs
            header.append(uint32: entry.localOffset)
            header.append(nameData)

            handle.write(header)
            offset += UInt32(header.count)
        }

        // 结束记录
        var eocd = Data()
        eocd.append(uint32: 0x0605_4b50)
        eocd.append(uint16: 0)                           // disk number
        eocd.append(uint16: 0)                           // central dir disk
        eocd.append(uint16: UInt16(central.count))
        eocd.append(uint16: UInt16(central.count))
        eocd.append(uint32: offset - centralStart)
        eocd.append(uint32: centralStart)
        eocd.append(uint16: 0)                           // comment length
        handle.write(eocd)

        progress?(1)
        return destination
    }

    // MARK: - 内部结构

    private struct CentralEntry {
        let name: String
        let method: UInt16
        let crc: UInt32
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let localOffset: UInt32
        let dosTime: UInt16
        let dosDate: UInt16
    }

    /// 从尾部找 EOCD，再读中央目录
    private static func readCentralDirectory(_ data: Data) throws -> [CentralEntry] {
        // EOCD 至少 22 字节，注释最长 65535
        let maxBack = min(data.count, 22 + 65_535)
        var eocdOffset: Int?
        var cursor = data.count - 22
        let lowerBound = data.count - maxBack
        while cursor >= max(0, lowerBound) {
            if data.readUInt32(at: cursor) == 0x0605_4b50 {
                eocdOffset = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else {
            throw ZipError.unsupported("不是有效的 ZIP（没找到结束记录）。7z / rar 请用专门的工具解开。")
        }

        let entryCount = Int(data.readUInt16(at: eocd + 10))
        let centralSize = Int(data.readUInt32(at: eocd + 12))
        let centralStart = Int(data.readUInt32(at: eocd + 16))
        guard centralStart >= 0, centralStart + centralSize <= data.count else {
            throw ZipError.badArchive("中央目录越界")
        }

        var entries: [CentralEntry] = []
        var offset = centralStart
        for _ in 0..<entryCount {
            guard data.readUInt32(at: offset) == 0x0201_4b50 else { break }
            let method = data.readUInt16(at: offset + 10)
            let dosTime = data.readUInt16(at: offset + 12)
            let dosDate = data.readUInt16(at: offset + 14)
            let crc = data.readUInt32(at: offset + 16)
            let compressedSize = data.readUInt32(at: offset + 20)
            let uncompressedSize = data.readUInt32(at: offset + 24)
            let nameLength = Int(data.readUInt16(at: offset + 28))
            let extraLength = Int(data.readUInt16(at: offset + 30))
            let commentLength = Int(data.readUInt16(at: offset + 32))
            let localOffset = data.readUInt32(at: offset + 42)

            let nameStart = offset + 46
            guard nameStart + nameLength <= data.count else { break }
            let name = String(data: data.subdata(in: nameStart..<(nameStart + nameLength)), encoding: .utf8)
                ?? String(decoding: data.subdata(in: nameStart..<(nameStart + nameLength)), as: UTF8.self)

            if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF {
                throw ZipError.unsupported("这是 ZIP64 格式（超过 4GB），当前版本不支持")
            }

            entries.append(CentralEntry(
                name: name,
                method: method,
                crc: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localOffset: localOffset,
                dosTime: dosTime,
                dosDate: dosDate
            ))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }

    /// 按本地文件头定位真实数据起点，取出这一条目的压缩数据
    private static func rawEntryData(_ data: Data, entry: CentralEntry) throws -> Data {
        let offset = Int(entry.localOffset)
        guard offset + 30 <= data.count, data.readUInt32(at: offset) == 0x0403_4b50 else {
            throw ZipError.badArchive("\(entry.name) 的本地头损坏")
        }
        let nameLength = Int(data.readUInt16(at: offset + 26))
        let extraLength = Int(data.readUInt16(at: offset + 28))
        let start = offset + 30 + nameLength + extraLength
        let end = start + Int(entry.compressedSize)
        guard end <= data.count else {
            throw ZipError.badArchive("\(entry.name) 数据越界")
        }
        return data.subdata(in: start..<end)
    }

    /// raw deflate 压缩
    private static func deflate(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }

        var stream = z_stream()
        // -MAX_WBITS = raw deflate（ZIP 用的就是裸流，没有 zlib 头尾）
        var status = deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw ZipError.badArchive("压缩器初始化失败") }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)

            repeat {
                let produced: Int = buffer.withUnsafeMutableBytes { out -> Int in
                    stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = zlib.deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 { output.append(buffer, count: produced) }
                if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {
                    throw ZipError.badArchive("压缩失败（zlib \(status)）")
                }
            } while status != Z_STREAM_END
        }
        return output
    }

    /// raw inflate 解压
    private static func inflate(_ input: Data, expectedSize: Int) throws -> Data {
        guard !input.isEmpty else { return Data() }

        var stream = z_stream()
        var status = inflateInit2_(
            &stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw ZipError.badArchive("解压器初始化失败") }
        defer { inflateEnd(&stream) }

        var output = Data()
        if expectedSize > 0 { output.reserveCapacity(expectedSize) }
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)

            repeat {
                let produced: Int = buffer.withUnsafeMutableBytes { out -> Int in
                    stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = zlib.inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 { output.append(buffer, count: produced) }
                if status == Z_STREAM_END { break }
                if status != Z_OK { throw ZipError.badArchive("解压失败（zlib \(status)），包可能损坏") }
            } while true
        }
        return output
    }

    /// 目录穿越防护：`../../etc/passwd` → `etc/passwd`
    private static func sanitize(_ name: String) -> String {
        var parts: [String] = []
        for component in name.split(separator: "/") {
            let piece = String(component)
            if piece.isEmpty || piece == "." { continue }
            if piece == ".." { continue }
            parts.append(piece)
        }
        return parts.joined(separator: "/")
    }

    private static func dosTimestamp(_ date: Date) -> (UInt16, UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, components.year ?? 2026))
        let month = components.month ?? 1
        let day = components.day ?? 1
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = (components.second ?? 0) / 2

        let time = UInt16((hour << 11) | (minute << 5) | second)
        let dateValue = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (time, dateValue)
    }
}

// MARK: - Data 读写小工具

private extension Data {

    func readUInt16(at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        return withUnsafeBytes { raw -> UInt16 in
            let base = raw.bindMemory(to: UInt8.self)
            return UInt16(base[offset]) | (UInt16(base[offset + 1]) << 8)
        }
    }

    func readUInt32(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        return withUnsafeBytes { raw -> UInt32 in
            let base = raw.bindMemory(to: UInt8.self)
            return UInt32(base[offset])
                | (UInt32(base[offset + 1]) << 8)
                | (UInt32(base[offset + 2]) << 16)
                | (UInt32(base[offset + 3]) << 24)
        }
    }
}

private extension Data {
    mutating func append(uint16 value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func append(uint32 value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
