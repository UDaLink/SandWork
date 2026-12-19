import Foundation
import CryptoKit

public enum Hashing {
    private static let chunkSize = 4 * 1024 * 1024

    /// Streams a file through SHA-256 without loading it fully into memory.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw SandWorkError.io("无法读取文件：\(url.path)")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // Drain each chunk's autoreleased buffer right away; otherwise hashing a
            // 100 MB file leaves every 4 MB chunk resident until the caller's pool drains.
            let reachedEnd = try autoreleasepool {
                let data = try handle.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { return true }
                hasher.update(data: data)
                return false
            }
            if reachedEnd { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of string: String) -> String {
        sha256Hex(of: Data(string.utf8))
    }
}