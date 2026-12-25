import Foundation

/// The list of files at the end of a zip on this Mac, for telling what a document really is (HD-177). An agent writes the
/// file: anything out of place (a cut file, a comment that could hide a second list, zip64) is not read as a zip.
struct ZipDirectory {
    struct Entry {
        /// Lower-cased, `/` as the separator: Office doesn't tell names apart by case.
        let name: String
        let method: UInt16
        let size: Int
        let offset: Int
    }

    let entries: [Entry]
    private let path: String
    private static let maxDirectoryBytes = 16 << 20

    /// Off the main thread.
    init?(path: String) {
        guard !isSpecialFile(path), let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? file.close() }
        guard let length = try? file.seekToEnd(), length >= 22, let end = Self.read(file, at: Int(length) - 22, count: 22),
              end.starts(with: Data("PK\u{5}\u{6}".utf8)) else { return nil }
        let count = Self.number(end, 10, 2), size = Self.number(end, 12, 4), start = Self.number(end, 16, 4)
        guard size <= Self.maxDirectoryBytes, start + size == Int(length) - 22, let list = Self.read(file, at: start, count: size) else { return nil }
        var entries: [Entry] = [], at = 0
        while at < list.count {
            // No more than declared: a directory of nothing but tiny entries would take many times its size in memory.
            guard entries.count < count, at + 46 <= list.count, list[at..<at + 4] == Data("PK\u{1}\u{2}".utf8) else { return nil }
            let nameEnd = at + 46 + Self.number(list, at + 28, 2)
            guard nameEnd <= list.count else { return nil }
            entries.append(Entry(name: String(decoding: list[at + 46..<nameEnd], as: UTF8.self).lowercased().replacingOccurrences(of: "\\", with: "/"),
                                 method: UInt16(Self.number(list, at + 10, 2)), size: Self.number(list, at + 24, 4), offset: Self.number(list, at + 42, 4)))
            at = nameEnd + Self.number(list, at + 30, 2) + Self.number(list, at + 32, 2)
        }
        guard at == list.count, entries.count == count else { return nil }
        self.entries = entries
        self.path = path
    }

    func contains(_ name: String) -> Bool { entries.contains { $0.name == name } }

    /// The bytes of a file kept uncompressed; nil: compressed or over `maxBytes`.
    func stored(_ entry: Entry, maxBytes: Int) -> Data? {
        guard entry.method == 0, entry.size <= maxBytes, let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? file.close() }
        guard let head = Self.read(file, at: entry.offset, count: 30), head.starts(with: Data("PK\u{3}\u{4}".utf8)) else { return nil }
        return Self.read(file, at: entry.offset + 30 + Self.number(head, 26, 2) + Self.number(head, 28, 2), count: entry.size)
    }

    private static func read(_ file: FileHandle, at offset: Int, count: Int) -> Data? {
        guard (try? file.seek(toOffset: UInt64(offset))) != nil else { return nil }
        if count == 0 { return Data() }
        guard let data = try? file.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    /// Little-endian, `bytes` long.
    private static func number(_ data: Data, _ at: Int, _ bytes: Int) -> Int {
        (0..<bytes).reduce(0) { $0 | Int(data[data.startIndex + at + $1]) << (8 * $1) }
    }
}
