import Foundation
import Compression

/// Minimal ZIP reader/writer for OOXML containers.
///
/// Supports stored (0) and deflate (8) entries, UTF-8 names, and archives below 4 GB.
/// Implemented in-house to keep SandWork free of third-party dependencies.
public struct ZipArchive {
    private struct Entry {
        let name: String
        let method: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let data: Data
    private let entries: [String: Entry]
    public let names: [String]

    public init(data: Data) throws {
        self.data = data
        guard data.count >= 22 else { throw SandWorkError.documentFormatError("ZIP 文件过短") }

        // Locate End Of Central Directory record (scan backwards, allowing up to 64 KB comment).
        let maxComment = 65535
        let lowerBound = max(0, data.count - 22 - maxComment)
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= lowerBound {
            if data.littleEndianUInt32(at: cursor) == 0x06054b50 {
                let commentLength = Int(data.littleEndianUInt16(at: cursor + 20))
                if cursor + 22 + commentLength == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else {
            throw SandWorkError.documentFormatError("找不到 ZIP 目录结尾")
        }

        let entryCount = Int(data.littleEndianUInt16(at: eocd + 10))
        let directorySize = Int(data.littleEndianUInt32(at: eocd + 12))
        let directoryOffset = Int(data.littleEndianUInt32(at: eocd + 16))
        guard directoryOffset >= 0, directorySize >= 0, directoryOffset + directorySize <= data.count else {
            throw SandWorkError.documentFormatError("ZIP 中央目录越界")
        }

        var parsed: [String: Entry] = [:]
        var order: [String] = []
        var pos = directoryOffset
        for _ in 0..<entryCount {
            guard pos + 46 <= data.count, data.littleEndianUInt32(at: pos) == 0x02014b50 else {
                throw SandWorkError.documentFormatError("ZIP 中央目录条目损坏")
            }
            let method = data.littleEndianUInt16(at: pos + 10)
            let crc = data.littleEndianUInt32(at: pos + 16)
            let compressedSize = Int(data.littleEndianUInt32(at: pos + 20))
            let uncompressedSize = Int(data.littleEndianUInt32(at: pos + 24))
            let nameLength = Int(data.littleEndianUInt16(at: pos + 28))
            let extraLength = Int(data.littleEndianUInt16(at: pos + 30))
            let commentLength = Int(data.littleEndianUInt16(at: pos + 32))
            let localOffset = Int(data.littleEndianUInt32(at: pos + 42))
            guard pos + 46 + nameLength <= data.count else {
                throw SandWorkError.documentFormatError("ZIP 文件名越界")
            }
            let nameData = data.subdata(in: (pos + 46)..<(pos + 46 + nameLength))
            let name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            if !name.hasSuffix("/") {
                parsed[name] = Entry(name: name,
                                     method: method,
                                     crc32: crc,
                                     compressedSize: compressedSize,
                                     uncompressedSize: uncompressedSize,
                                     localHeaderOffset: localOffset)
                order.append(name)
            }
            pos += 46 + nameLength + extraLength + commentLength
        }
        self.entries = parsed
        self.names = order
    }

    public func contains(_ name: String) -> Bool {
        entries[name] != nil
    }

    public func data(for name: String) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        let local = entry.localHeaderOffset
        guard local >= 0, local + 30 <= data.count, data.littleEndianUInt32(at: local) == 0x04034b50 else {
            throw SandWorkError.documentFormatError("ZIP 本地文件头损坏：\(name)")
        }
        let nameLength = Int(data.littleEndianUInt16(at: local + 26))
        let extraLength = Int(data.littleEndianUInt16(at: local + 28))
        let start = local + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard start >= 0, end <= data.count, entry.uncompressedSize >= 0 else {
            throw SandWorkError.documentFormatError("ZIP 数据越界：\(name)")
        }
        let payload = data.subdata(in: start..<end)
        let result: Data
        switch entry.method {
        case 0:
            result = payload
        case 8:
            guard let inflated = ZipArchive.inflateRaw(payload, expectedSize: entry.uncompressedSize) else {
                throw SandWorkError.documentFormatError("ZIP 解压失败：\(name)")
            }
            result = inflated
        default:
            throw SandWorkError.documentFormatError("不支持的 ZIP 压缩方式 \(entry.method)：\(name)")
        }
        return result
    }

    /// Builds a ZIP archive from ordered entries. Non-ASCII names are flagged as UTF-8.
    public static func build(entries: [(name: String, data: Data)]) -> Data {
        var output = Data()
        var central = Data()
        var offset = 0

        for (name, raw) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(raw)
            var method: UInt16 = 0
            var payload = raw
            if !raw.isEmpty, let deflated = deflateRaw(raw), deflated.count < raw.count {
                method = 8
                payload = deflated
            }
            let flags: UInt16 = 0x0800 // UTF-8 file name
            let dosTime: UInt16 = 0
            let dosDate: UInt16 = 0x21 // 1980-01-01

            // Local file header
            output.appendLE(UInt32(0x04034b50))
            output.appendLE(UInt16(20))
            output.appendLE(flags)
            output.appendLE(method)
            output.appendLE(dosTime)
            output.appendLE(dosDate)
            output.appendLE(crc)
            output.appendLE(UInt32(payload.count))
            output.appendLE(UInt32(raw.count))
            output.appendLE(UInt16(nameData.count))
            output.appendLE(UInt16(0))
            output.append(nameData)
            output.append(payload)

            // Central directory header
            central.appendLE(UInt32(0x02014b50))
            central.appendLE(UInt16(20))
            central.appendLE(UInt16(20))
            central.appendLE(flags)
            central.appendLE(method)
            central.appendLE(dosTime)
            central.appendLE(dosDate)
            central.appendLE(crc)
            central.appendLE(UInt32(payload.count))
            central.appendLE(UInt32(raw.count))
            central.appendLE(UInt16(nameData.count))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt32(0))
            central.appendLE(UInt32(offset))
            central.append(nameData)

            offset += 30 + nameData.count + payload.count
        }

        let centralOffset = output.count
        output.append(central)
        let centralSize = central.count
        output.appendLE(UInt32(0x06054b50))
        output.appendLE(UInt16(0))
        output.appendLE(UInt16(0))
        output.appendLE(UInt16(entries.count))
        output.appendLE(UInt16(entries.count))
        output.appendLE(UInt32(centralSize))
        output.appendLE(UInt32(centralOffset))
        output.appendLE(UInt16(0))
        return output
    }

    // MARK: - Compression

    private static func deflateRaw(_ data: Data) -> Data? {
        let capacity = data.count + data.count / 100 + 128
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstBase, capacity, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.removeSubrange(written..<output.count)
        return output
    }

    private static func inflateRaw(_ data: Data, expectedSize: Int) -> Data? {
        if expectedSize == 0 { return Data() }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, expectedSize, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { return nil }
        return output
    }

    // MARK: - CRC32

    private static let crcTable: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var c = UInt32(index)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for byte in bytes {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = crcTable[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

private extension Data {
    func littleEndianUInt16(at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let b0 = UInt16(self[index(startIndex, offsetBy: offset)])
        let b1 = UInt16(self[index(startIndex, offsetBy: offset + 1)])
        return b0 | (b1 << 8)
    }

    func littleEndianUInt32(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        let b0 = UInt32(self[index(startIndex, offsetBy: offset)])
        let b1 = UInt32(self[index(startIndex, offsetBy: offset + 1)])
        let b2 = UInt32(self[index(startIndex, offsetBy: offset + 2)])
        let b3 = UInt32(self[index(startIndex, offsetBy: offset + 3)])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}