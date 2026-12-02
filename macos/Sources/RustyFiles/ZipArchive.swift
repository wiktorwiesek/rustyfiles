import Compression
import Foundation

/// Where a zip's bytes come from: a file read by range with `pread` (never mapped: a share that drops or a disk pulled out
/// would fault mapped pages, and a long-lived EPUB / CBZ view would hold the mapping), or memory (the self-tests'). `pread`
/// takes no shared file position, so reads from several threads are safe. The descriptor closes with the last copy of the archive.
private final class ZipSource: @unchecked Sendable {
    let size: Int
    private let fd: Int32
    private let memory: Data?

    init(data: Data) {
        size = data.count
        fd = -1
        memory = data
    }

    init(url: URL) throws {
        let d = open(url.path, O_RDONLY | O_CLOEXEC)
        guard d >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var info = stat()
        guard fstat(d, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let n = Int(exactly: info.st_size) else {
            let code = errno
            close(d)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code == 0 ? EINVAL : code))
        }
        fd = d
        size = n
        memory = nil
    }

    deinit { if fd >= 0 { close(fd) } }

    /// `count` bytes at `offset`; a read that falls short (the file shrank) is an error.
    func read(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= size, count <= size - offset else { throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
        if let memory { return memory.subdata(in: memory.startIndex + offset..<memory.startIndex + offset + count) }
        var out = Data(count: count)
        var done = 0
        while done < count {
            let n = out.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, off_t(offset + done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard n > 0 else { throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
            done += n
        }
        return out
    }
}

/// A read-only zip: the central directory is read, entries are inflated one at a time into a buffer of the
/// size the directory declares, which is checked against the caller's limit first (a zip bomb costs nothing).
/// Used for .xlsx, .ods, .epub and .cbz, and for the covers of books in the icon views. Only the end record, the
/// directory and the entry asked for are read, in ranges. Encrypted entries and methods other than stored and
/// deflate are refused.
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

    private let source: ZipSource
    private(set) var entries: [Entry] = []
    private var byName: [String: Int] = [:]
    private var byLowercasedName: [String: Int] = [:]

    private static let maxEntries = 100_000
    /// A directory of 100,000 entries with long names is a few MB; a bigger claim is not a real archive's.
    private static let maxDirectory = 64 << 20

    init(url: URL) throws {
        source = try ZipSource(url: url)
        try readDirectory()
    }

    init(data: Data) throws {
        source = ZipSource(data: data)
        try readDirectory()
    }

    func entry(named name: String) -> Entry? {
        if let i = byName[name] { return entries[i] }
        return byLowercasedName[name.lowercased()].map { entries[$0] }
    }

    // MARK: directory

    private static func u16(_ d: Data, _ at: Int) -> UInt16 {
        UInt16(d[d.startIndex + at]) | UInt16(d[d.startIndex + at + 1]) << 8
    }

    private static func u32(_ d: Data, _ at: Int) -> UInt32 { UInt32(u16(d, at)) | UInt32(u16(d, at + 2)) << 16 }
    private static func u64(_ d: Data, _ at: Int) -> UInt64 { UInt64(u32(d, at)) | UInt64(u32(d, at + 4)) << 32 }

    private mutating func readDirectory() throws {
        let n = source.size
        guard n >= 22 else { throw PreviewReadError.corrupt(String(localized: "This isn’t a zip archive.")) }
        // the end record is in the last 64 KB (plus its own 22 bytes): its comment may be long
        let tailStart = max(0, n - 22 - 65_535)
        let tail = try source.read(at: tailStart, count: n - tailStart)
        var eocd = -1
        var i = tail.count - 22
        while i >= 0 {
            if Self.u32(tail, i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw PreviewReadError.corrupt(String(localized: "This isn’t a zip archive.")) }
        var count = UInt64(Self.u16(tail, eocd + 10))
        var dirSize = UInt64(Self.u32(tail, eocd + 12))
        var dirOffset = UInt64(Self.u32(tail, eocd + 16))
        if (count == 0xFFFF || dirOffset == 0xFFFF_FFFF || dirSize == 0xFFFF_FFFF), eocd >= 20, Self.u32(tail, eocd - 20) == 0x0706_4B50 {
            // the ZIP64 end record: its place is a 64-bit number from the file, so it is checked before it is used
            if let z = Int(exactly: Self.u64(tail, eocd - 20 + 8)), z >= 0, z <= n - 56 {
                let record = try source.read(at: z, count: 56)
                if Self.u32(record, 0) == 0x0606_4B50 {
                    count = Self.u64(record, 32)
                    dirSize = Self.u64(record, 40)
                    dirOffset = Self.u64(record, 48)
                }
            }
        }
        guard dirOffset <= UInt64(n), dirSize <= UInt64(n) - dirOffset, dirSize <= UInt64(Self.maxDirectory), count <= UInt64(Self.maxEntries) else {
            throw PreviewReadError.corrupt(String(localized: "The zip archive’s directory is damaged."))
        }
        let dir = try source.read(at: Int(dirOffset), count: Int(dirSize))
        let end = dir.count
        var p = 0
        entries.reserveCapacity(Int(count))
        while p + 46 <= end, Self.u32(dir, p) == 0x0201_4B50, entries.count < Self.maxEntries {
            let flags = Self.u16(dir, p + 8), method = Self.u16(dir, p + 10)
            var csize = UInt64(Self.u32(dir, p + 20)), size = UInt64(Self.u32(dir, p + 24))
            let nameLen = Int(Self.u16(dir, p + 28)), extraLen = Int(Self.u16(dir, p + 30)), commentLen = Int(Self.u16(dir, p + 32))
            var offset = UInt64(Self.u32(dir, p + 42))
            guard p + 46 + nameLen + extraLen + commentLen <= end else { break }
            let nameBytes = dir.subdata(in: dir.startIndex + p + 46..<dir.startIndex + p + 46 + nameLen)
            let name = String(data: nameBytes, encoding: .utf8) ?? String(data: nameBytes, encoding: .isoLatin1) ?? ""
            // ZIP64: the fields that did not fit are in the extra record, in a fixed order
            var e = p + 46 + nameLen
            let extraEnd = e + extraLen
            while e + 4 <= extraEnd {
                let id = Self.u16(dir, e), len = Int(Self.u16(dir, e + 2))
                if id == 1 {
                    var q = e + 4
                    if size == 0xFFFF_FFFF, q + 8 <= extraEnd { size = Self.u64(dir, q); q += 8 }
                    if csize == 0xFFFF_FFFF, q + 8 <= extraEnd { csize = Self.u64(dir, q); q += 8 }
                    if offset == 0xFFFF_FFFF, q + 8 <= extraEnd { offset = Self.u64(dir, q) }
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

    /// The entry's bytes; at most `limit` of them (`truncated` says whether there were more). Only what is needed is read:
    /// a stored entry's first `limit` bytes, a deflated one as far as the output goes.
    func read(_ entry: Entry, limit: Int, allowTruncated: Bool = false) throws -> (data: Data, truncated: Bool) {
        guard entry.flags & 1 == 0 else { throw PreviewReadError.corrupt(String(localized: "This part of the archive is encrypted.")) }
        let damaged = PreviewReadError.corrupt(String(localized: "The zip archive is damaged."))
        let n = source.size
        guard n >= 30, entry.offset <= UInt64(n - 30) else { throw damaged }
        let local = Int(entry.offset)
        let header = try source.read(at: local, count: 30)
        guard Self.u32(header, 0) == 0x0403_4B50 else { throw damaged }
        // the header's own lengths may point past the end of the file
        let start = local + 30 + Int(Self.u16(header, 26)) + Int(Self.u16(header, 28))
        guard start <= n, entry.compressedSize <= UInt64(n - start) else { throw damaged }
        let truncated = entry.size > UInt64(max(limit, 0))
        if truncated, !allowTruncated { throw PreviewReadError.tooLarge }
        let want = Int(min(entry.size, UInt64(max(limit, 0))))
        switch entry.method {
        case 0:
            // stored: the two sizes are the same, or the entry is malformed
            guard entry.compressedSize == entry.size else { throw damaged }
            return (try source.read(at: start, count: want), truncated)
        case 8:
            guard want > 0 else { return (Data(), false) }
            let compressed = Int(entry.compressedSize)
            let out = try inflate(at: start, compressed: compressed, want: want)
            // the buffer was the declared size: a result of another size is a damaged entry, unless it was cut on purpose
            guard out.count == want || (truncated && !out.isEmpty) else { throw damaged }
            return (out, truncated)
        default:
            throw PreviewReadError.unsupported
        }
    }

    /// Raw deflate from `compressed` bytes at `start`, read 64 KB at a time, until `want` bytes are out or the stream ends.
    private func inflate(at start: Int, compressed: Int, want: Int) throws -> Data {
        var out = Data(count: want)
        var produced = 0
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw PreviewReadError.corrupt(String(localized: "The zip archive is damaged."))
        }
        defer { compression_stream_destroy(&stream) }
        var failure: Error?
        out.withUnsafeMutableBytes { dst in
            stream.dst_ptr = dst.bindMemory(to: UInt8.self).baseAddress!
            stream.dst_size = want
            var consumed = 0
            var status = COMPRESSION_STATUS_OK
            while status == COMPRESSION_STATUS_OK, stream.dst_size > 0 {
                let take = min(64 << 10, compressed - consumed)
                let input: Data
                do { input = try source.read(at: start + consumed, count: take) } catch {
                    failure = error
                    return
                }
                let final = consumed + take >= compressed
                input.withUnsafeBytes { src in
                    stream.src_ptr = src.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(bitPattern: 1)!
                    stream.src_size = take
                    status = compression_stream_process(&stream, final ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                }
                consumed += take - stream.src_size
                // all input given and nothing more comes out: the stream ended (or was cut)
                if final, stream.src_size == 0, status == COMPRESSION_STATUS_OK, stream.dst_size > 0 { break }
            }
            if status == COMPRESSION_STATUS_ERROR { failure = PreviewReadError.corrupt(String(localized: "The zip archive is damaged.")) }
            produced = want - stream.dst_size
        }
        if let failure { throw failure }
        return out.prefix(produced)
    }

    func read(named name: String, limit: Int) throws -> Data {
        guard let e = entry(named: name) else { throw PreviewReadError.corrupt(String(localized: "The file has no “\(name)”.")) }
        return try read(e, limit: limit).data
    }
}
