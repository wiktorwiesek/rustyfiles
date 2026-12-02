import Compression
import Foundation

/// A read-only zip: the central directory is read, entries are inflated one at a time into a buffer of the
/// size the directory declares, which is checked against the caller's limit first (a zip bomb costs nothing).
/// Used for .xlsx, .ods, .epub and .cbz. The file is mapped, not read into memory. Encrypted entries and
/// methods other than stored and deflate are refused.
struct ZipArchive {
    struct Entry {
        var name: String
        var method: UInt16
        var flags: UInt16
        var compressedSize: UInt64
        var size: UInt64
        var offset: UInt64
        var isDirectory: Bool { name.hasSuffix("/") }
    }

    private let data: Data
    private(set) var entries: [Entry] = []
    private var byName: [String: Int] = [:]
    private var byLowercasedName: [String: Int] = [:]

    private static let maxEntries = 100_000

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .mappedIfSafe)
        try readDirectory()
    }

    init(data: Data) throws {
        self.data = data
        try readDirectory()
    }

    func entry(named name: String) -> Entry? {
        if let i = byName[name] { return entries[i] }
        return byLowercasedName[name.lowercased()].map { entries[$0] }
    }

    // MARK: directory

    private func u16(_ at: Int) -> UInt16 {
        UInt16(data[data.startIndex + at]) | UInt16(data[data.startIndex + at + 1]) << 8
    }

    private func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
    private func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) | UInt64(u32(at + 4)) << 32 }

    private mutating func readDirectory() throws {
        let n = data.count
        guard n >= 22 else { throw PreviewReadError.corrupt(String(localized: "This isn’t a zip archive.")) }
        // the end record is in the last 64 KB (plus its own 22 bytes): its comment may be long
        var eocd = -1
        var i = n - 22
        let stop = max(0, n - 22 - 65_535)
        while i >= stop {
            if u32(i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw PreviewReadError.corrupt(String(localized: "This isn’t a zip archive.")) }
        var count = UInt64(u16(eocd + 10))
        var dirSize = UInt64(u32(eocd + 12))
        var dirOffset = UInt64(u32(eocd + 16))
        if (count == 0xFFFF || dirOffset == 0xFFFF_FFFF || dirSize == 0xFFFF_FFFF), eocd >= 20, u32(eocd - 20) == 0x0706_4B50 {
            // the ZIP64 end record: its place is a 64-bit number from the file, so it is checked before it is used
            if let z = Int(exactly: u64(eocd - 20 + 8)), z >= 0, z <= n - 56, u32(z) == 0x0606_4B50 {
                count = u64(z + 32)
                dirSize = u64(z + 40)
                dirOffset = u64(z + 48)
            }
        }
        guard dirOffset <= UInt64(n), dirSize <= UInt64(n) - dirOffset, count <= UInt64(Self.maxEntries) else {
            throw PreviewReadError.corrupt(String(localized: "The zip archive’s directory is damaged."))
        }
        var p = Int(dirOffset)
        let end = Int(dirOffset + dirSize)
        entries.reserveCapacity(Int(count))
        while p + 46 <= end, u32(p) == 0x0201_4B50, entries.count < Self.maxEntries {
            let flags = u16(p + 8), method = u16(p + 10)
            var csize = UInt64(u32(p + 20)), size = UInt64(u32(p + 24))
            let nameLen = Int(u16(p + 28)), extraLen = Int(u16(p + 30)), commentLen = Int(u16(p + 32))
            var offset = UInt64(u32(p + 42))
            guard p + 46 + nameLen + extraLen + commentLen <= end else { break }
            let nameBytes = data.subdata(in: data.startIndex + p + 46..<data.startIndex + p + 46 + nameLen)
            let name = String(data: nameBytes, encoding: .utf8) ?? String(data: nameBytes, encoding: .isoLatin1) ?? ""
            // ZIP64: the fields that did not fit are in the extra record, in a fixed order
            var e = p + 46 + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd {
                let id = u16(e), len = Int(u16(e + 2))
                if id == 1 {
                    var q = e + 4
                    if size == 0xFFFF_FFFF, q + 8 <= extraEnd { size = u64(q); q += 8 }
                    if csize == 0xFFFF_FFFF, q + 8 <= extraEnd { csize = u64(q); q += 8 }
                    if offset == 0xFFFF_FFFF, q + 8 <= extraEnd { offset = u64(q) }
                }
                e += 4 + len
            }
            // names with a path that climbs out ("../") are never looked up by anything here, but keep them out of the list
            if !name.contains("../") {
                byName[name] = entries.count
                if byLowercasedName[name.lowercased()] == nil { byLowercasedName[name.lowercased()] = entries.count }
                entries.append(Entry(name: name, method: method, flags: flags, compressedSize: csize, size: size, offset: offset))
            }
            p += 46 + nameLen + extraLen + commentLen
        }
    }

    // MARK: reading

    /// The entry's bytes; at most `limit` of them (`truncated` says whether there were more).
    func read(_ entry: Entry, limit: Int, allowTruncated: Bool = false) throws -> (data: Data, truncated: Bool) {
        guard entry.flags & 1 == 0 else { throw PreviewReadError.corrupt(String(localized: "This part of the archive is encrypted.")) }
        let n = data.count
        guard n >= 30, entry.offset <= UInt64(n - 30) else { throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
        let local = Int(entry.offset)
        guard u32(local) == 0x0403_4B50 else { throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
        // the header's own lengths may point past the end of the file
        let start = local + 30 + Int(u16(local + 26)) + Int(u16(local + 28))
        guard start <= n, entry.compressedSize <= UInt64(n - start) else { throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
        let stored = data.subdata(in: data.startIndex + start..<data.startIndex + start + Int(entry.compressedSize))
        let truncated = entry.size > UInt64(limit)
        if truncated, !allowTruncated { throw PreviewReadError.tooLarge }
        let want = Int(min(entry.size, UInt64(limit)))
        switch entry.method {
        case 0:
            return (stored.prefix(want), truncated)
        case 8:
            guard want > 0 else { return (Data(), false) }
            var out = Data(count: want)
            let got = out.withUnsafeMutableBytes { dst in
                stored.withUnsafeBytes { src in
                    compression_decode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, want,
                        src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            // the buffer was the declared size: a result of another size is a damaged entry, unless it was cut on purpose
            guard got == want || (truncated && got > 0) else { throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
            return (out.prefix(got), truncated)
        default:
            throw PreviewReadError.unsupported
        }
    }

    func read(named name: String, limit: Int) throws -> Data {
        guard let e = entry(named: name) else { throw PreviewReadError.corrupt(String(localized: "The file has no “\(name)”.")) }
        return try read(e, limit: limit).data
    }
}
