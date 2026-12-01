import Foundation

/// What Finder writes into a Trash's `.DS_Store` when it trashes something: under the item's name in the Trash,
/// "ptbL" (the folder it came from, relative to the root of the disk) and "ptbN" (its original name, which differs
/// when the Trash had to rename it). That is all Finder's Put Back knows, so it is all there is to read.
///
/// The file format (a buddy allocator holding a B-tree of records, all numbers big endian) is the one documented
/// for .DS_Store files; the reader is adapted from Strata Files (MIT). The file can be written by anything that
/// runs as the user, so every read is bounds-checked, each block is visited once, the depth, record count and
/// bytes read are capped, and anything unexpected ends the walk: a damaged or crafted file gives fewer records
/// (or none), never a crash or a long stall. Only the two Put Back values are decoded.
nonisolated enum DSStore {
    struct PutBack: Equatable, Sendable {
        /// "Users/me/Desktop" (or with a trailing slash): relative to the disk's root.
        let folder: String
        let name: String
    }

    static let maxFileSize = 16 << 20

    /// The records by the item's name in the Trash. Only a regular file is read (never through a link).
    static func putBackRecords(at url: URL) -> [String: PutBack] {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size <= maxFileSize else { return [:] }
        var data = Data(count: Int(info.st_size))
        var total = 0
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            while total < buffer.count {
                let n = read(fd, base + total, buffer.count - total)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return n == 0 }
                total += n
            }
            return true
        }
        return ok ? putBackRecords(data.prefix(total)) : [:]
    }

    static func putBackRecords(_ data: Data) -> [String: PutBack] {
        guard data.count <= maxFileSize else { return [:] }
        var folders: [String: String] = [:], names: [String: String] = [:]
        var reader = Reader(bytes: [UInt8](data))
        reader.walk { item, code, value in
            if code == "ptbL" { folders[item] = value } else if code == "ptbN" { names[item] = value }
        }
        var out: [String: PutBack] = [:]
        for (item, folder) in folders {
            if let name = names[item] { out[item] = PutBack(folder: folder, name: name) }
        }
        return out
    }

    private struct Reader {
        let bytes: [UInt8]
        private var seen = Set<Int>()
        private var records = 0
        private var consumed = 0
        private let budget: Int

        private static let maxDepth = 32, maxRecords = 100_000, maxName = 1024, maxString = 4096

        init(bytes: [UInt8]) {
            self.bytes = bytes
            budget = bytes.count * 2
        }

        /// Header: 1, "Bud1", then where the allocator's info block is and how big (offsets count from byte 4). That block lists
        /// where every block is, then a table of contents whose "DSDB" entry is the tree's master block.
        mutating func walk(_ found: (String, String, String) -> Void) {
            guard u32(0) == 1, tag(4) == "Bud1", let offset = u32(8), let size = u32(12),
                  let info = add(4, Int(offset)), fits(info, Int(size)), let count = u32(info), count <= 1 << 20 else { return }
            var blocks: [UInt32] = []
            for i in 0..<Int(count) {
                guard let v = u32(info + 8 + 4 * i) else { return }
                blocks.append(v)
            }
            // the list is padded to a multiple of 256 entries
            let tocStart = info + 8 + (Int(count) + 255) / 256 * 256 * 4
            guard let master = contents(at: tocStart)["DSDB"], let m = place(Int(master), blocks), let root = u32(m.start) else { return }
            node(Int(root), 0, blocks, found)
        }

        private func contents(at start: Int) -> [String: UInt32] {
            guard let count = u32(start), count <= 1024 else { return [:] }
            var out: [String: UInt32] = [:]
            var p = start + 4
            for _ in 0..<count {
                guard p < bytes.count else { break }
                let n = Int(bytes[p])
                guard fits(p + 1, n), let v = u32(p + 1 + n) else { break }
                out[String(decoding: bytes[(p + 1)..<(p + 1 + n)], as: UTF8.self)] = v
                p += 1 + n + 4
            }
            return out
        }

        /// A block's place: the low five bits of its address are log2 of its size.
        private func place(_ id: Int, _ blocks: [UInt32]) -> (start: Int, size: Int)? {
            guard id >= 0, id < blocks.count else { return nil }
            let v = blocks[id]
            let size = 1 << Int(v & 0x1F)
            guard let start = add(4, Int(v & ~0x1F)), fits(start, size) else { return nil }
            return (start, size)
        }

        private mutating func node(_ id: Int, _ depth: Int, _ blocks: [UInt32], _ found: (String, String, String) -> Void) {
            guard depth < Self.maxDepth, seen.insert(id).inserted, let b = place(id, blocks),
                  let rightmost = u32(b.start), let count = u32(b.start + 4) else { return }
            let end = b.start + b.size
            var p = b.start + 8
            for _ in 0..<count {
                if rightmost != 0 {
                    // an inner node: each record follows the child that holds the records before it
                    guard p + 4 <= end, let child = u32(p) else { return }
                    p += 4
                    node(Int(child), depth + 1, blocks, found)
                }
                guard records < Self.maxRecords, consumed < budget, let next = record(at: p, end: end, found) else { return }
                records += 1
                consumed += next - p
                p = next
            }
            if rightmost != 0 { node(Int(rightmost), depth + 1, blocks, found) }
        }

        /// One record: item name (UTF-16), property code, type, value. Returns where the next starts; nil when this one
        /// can't be read (a type that isn't known has no known length, so the rest of the node is left).
        private func record(at start: Int, end: Int, _ found: (String, String, String) -> Void) -> Int? {
            guard let n = u32(start), n <= Self.maxName, let item = utf16(start + 4, Int(n), end: end) else { return nil }
            var p = start + 4 + Int(n) * 2
            guard p + 8 <= end, let code = tag(p), let type = tag(p + 4) else { return nil }
            p += 8
            let size: Int
            switch type {
            case "bool": size = 1
            case "long", "shor", "type": size = 4
            case "comp", "dutc": size = 8
            case "blob", "book":
                guard let s = u32(p) else { return nil }
                size = 4 + Int(s)
            case "ustr":
                guard let s = u32(p), s <= Self.maxString else { return nil }
                if code == "ptbL" || code == "ptbN" {
                    guard let v = utf16(p + 4, Int(s), end: end) else { return nil }
                    found(item, code, v)
                }
                size = 4 + Int(s) * 2
            default: return nil
            }
            guard let next = add(p, size), next <= end else { return nil }
            return next
        }

        private func fits(_ start: Int, _ length: Int) -> Bool { start >= 0 && length >= 0 && start <= bytes.count && length <= bytes.count - start }

        private func add(_ a: Int, _ b: Int) -> Int? {
            let (sum, overflow) = a.addingReportingOverflow(b)
            return overflow ? nil : sum
        }

        private func u32(_ at: Int) -> UInt32? {
            guard fits(at, 4) else { return nil }
            return UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        }

        private func tag(_ at: Int) -> String? {
            fits(at, 4) ? String(decoding: bytes[at..<(at + 4)], as: UTF8.self) : nil
        }

        private func utf16(_ at: Int, _ units: Int, end: Int) -> String? {
            guard fits(at, units * 2), at + units * 2 <= end else { return nil }
            var u: [UInt16] = []
            u.reserveCapacity(units)
            for i in 0..<units { u.append(UInt16(bytes[at + 2 * i]) << 8 | UInt16(bytes[at + 2 * i + 1])) }
            return String(decoding: u, as: UTF16.self)
        }
    }
}
