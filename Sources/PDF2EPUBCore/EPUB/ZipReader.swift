import Foundation
import Compression

/// A minimal zip reader: stored or deflated entries, no zip64. Entries keep their
/// compressed bytes, so files nobody edits can be copied to a new archive untouched.
public struct ZipReader {
    public struct Entry {
        public var name: String
        public var isEncrypted: Bool
        var method: UInt16
        var crc: UInt32
        var size: Int
        /// The compressed bytes, as stored in the archive.
        var raw: Data
    }

    public enum ZipError: Error { case notAZip, unsupported, corrupt(String) }

    public private(set) var entries: [Entry] = []
    /// Nothing inside a book's text is anywhere near this big; a claim beyond it is bogus.
    static let maxEntrySize = 256 << 20

    public init(_ data: Data) throws {
        let d = [UInt8](data)
        func u16(_ i: Int) -> Int { Int(d[i]) | Int(d[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }

        // The end-of-central-directory record sits in the last 64 KB (it may carry a comment).
        guard d.count >= 22 else { throw ZipError.notAZip }
        var end = d.count - 22
        let limit = max(0, end - 0xFFFF)
        while u32(end) != 0x06054b50 {
            end -= 1
            if end < limit { throw ZipError.notAZip }
        }
        let count = u16(end + 10)
        var at = u32(end + 16)
        guard count != 0xFFFF, at != 0xFFFFFFFF else { throw ZipError.unsupported }

        for _ in 0..<count {
            guard at + 46 <= d.count, u32(at) == 0x02014b50 else { throw ZipError.corrupt("directory") }
            let flags = u16(at + 8), method = u16(at + 10), crc = u32(at + 16)
            let compressed = u32(at + 20), size = u32(at + 24)
            let nameLength = u16(at + 28), local = u32(at + 42)
            guard at + 46 + nameLength <= d.count else { throw ZipError.corrupt("directory") }
            let name = String(decoding: d[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self)
            at += 46 + nameLength + u16(at + 30) + u16(at + 32)
            guard compressed != 0xFFFFFFFF, size != 0xFFFFFFFF, local != 0xFFFFFFFF else { throw ZipError.unsupported }
            if name.hasSuffix("/") { continue }   // directories carry nothing
            guard method == 0 || method == 8 else { throw ZipError.unsupported }
            guard local + 30 <= d.count, u32(local) == 0x04034b50 else { throw ZipError.corrupt(name) }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + compressed <= d.count else { throw ZipError.corrupt(name) }
            entries.append(Entry(name: name, isEncrypted: flags & 1 != 0, method: UInt16(method), crc: UInt32(crc),
                                 size: size, raw: Data(d[start..<(start + compressed)])))
        }
    }

    public func entry(_ name: String) -> Entry? { entries.first { $0.name == name } }

    public func contents(_ name: String) throws -> Data? {
        try entry(name).map(Self.inflate)
    }

    static func inflate(_ e: Entry) throws -> Data {
        guard !e.isEncrypted else { throw ZipError.unsupported }
        guard e.size <= maxEntrySize else { throw ZipError.corrupt(e.name) }
        var out = e.raw
        if e.method == 8, e.size == 0 {
            out = Data()
        } else if e.method == 8 {
            out = Data(count: e.size)
            let written = out.withUnsafeMutableBytes { dst in
                e.raw.withUnsafeBytes { src -> Int in
                    guard let from = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, e.size,
                                                     from, e.raw.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == e.size else { throw ZipError.corrupt(e.name) }
        }
        guard CRC32.checksum(out) == e.crc else { throw ZipError.corrupt(e.name) }
        return out
    }
}
