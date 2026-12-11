import Compression
import Foundation
import PluginSDK
import zlib

/// Decode ZIP entries with bounded output buffers, CRC checks and validated relative paths.
/// No symlinks, traversal, encryption, ZIP64 or unbounded archives are accepted.
enum PluginArchiveInstaller {
    static func extract(_ archive: URL, to destination: URL) throws -> URL {
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 256 * 1024 * 1024 else { throw failure() }
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 256 * 1024 * 1024 + 1) ?? Data()
        guard data.count <= 256 * 1024 * 1024 else { throw failure() }
        let entries = try parse(data)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw failure() }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for entry in entries {
            try Task.checkCancellation()
            let target = destination.appendingPathComponent(entry.path)
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            let packed = data.subdata(in: entry.range)
            let contents: Data
            if entry.compression == 0 {
                guard packed.count == entry.expanded else { throw failure() }
                contents = packed
            } else {
                guard !packed.isEmpty else { throw failure() }
                var output = [UInt8](repeating: 0, count: entry.expanded + 1)
                let count = output.withUnsafeMutableBufferPointer { buffer in
                    packed.withUnsafeBytes { source in
                        compression_decode_buffer(buffer.baseAddress!, buffer.count,
                            source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_ZLIB)
                    }
                }
                guard count == entry.expanded else { throw failure() }
                contents = Data(output.prefix(count))
            }
            let checksum = contents.withUnsafeBytes { buffer in
                crc32(0, buffer.bindMemory(to: Bytef.self).baseAddress, uInt(buffer.count))
            }
            guard checksum == entry.crc else { throw failure() }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !FileManager.default.fileExists(atPath: target.path) else { throw failure() }
            try contents.write(to: target, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: entry.permissions], ofItemAtPath: target.path)
        }
        let roots = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "__MACOSX" && !$0.lastPathComponent.hasPrefix(".") }
        let root = FileManager.default.fileExists(atPath: destination.appendingPathComponent("manifest.json").path)
            ? destination : (roots.count == 1 ? roots[0] : destination)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("manifest.json").path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("integrity.json").path) else {
            throw PluginError.invalidState("压缩包中未找到唯一的完整插件目录")
        }
        return root
    }

    private struct Entry {
        let path: String
        let range: Range<Int>
        let compression: Int
        let expanded: Int
        let crc: UInt
        let permissions: Int
        let isDirectory: Bool
    }

    static func validate(_ data: Data) throws { _ = try parse(data) }

    private static func parse(_ data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        func word(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 2 <= bytes.count else { throw failure() }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func long(_ offset: Int) throws -> Int { try word(offset) | word(offset + 2) << 16 }
        guard bytes.count >= 22 else { throw failure() }
        var end: Int?
        for offset in stride(from: bytes.count - 22, through: max(0, bytes.count - 65_557), by: -1) {
            if try long(offset) == 0x06054b50, offset + 22 + (try word(offset + 20)) == bytes.count { end = offset; break }
        }
        guard let end, try word(end + 4) == 0, try word(end + 6) == 0,
              try word(end + 8) == word(end + 10) else { throw failure() }
        let count = try word(end + 10)
        var offset = try long(end + 16)
        let centralStart = offset
        let centralEnd = try offset + long(end + 12)
        guard count > 0, count <= 10_000, centralEnd == end else { throw failure() }
        var entries: [Entry] = []
        var expanded = 0
        var paths = Set<String>()
        for _ in 0..<count {
            guard try long(offset) == 0x02014b50 else { throw failure() }
            let flags = try word(offset + 8)
            let compression = try word(offset + 10)
            let length = try word(offset + 28)
            let extra = try word(offset + 30)
            let comment = try word(offset + 32)
            let unixType = try (long(offset + 38) >> 16) & 0xf000
            let next = offset + 46 + length + extra + comment
            guard flags & 1 == 0, [0, 8].contains(compression), [0, 0x8000, 0x4000].contains(unixType),
                  next <= centralEnd, try word(offset + 34) == 0,
                  let path = String(bytes: bytes[(offset + 46)..<(offset + 46 + length)], encoding: .utf8),
                  !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
                  !path.unicodeScalars.contains(where: { $0.value < 32 }),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0 == "." }),
                  paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw failure() }
            let local = try long(offset + 42)
            guard try long(local) == 0x04034b50 else { throw failure() }
            let localLength = try word(local + 26)
            let localExtra = try word(local + 28)
            let localEnd = local + 30 + localLength + localExtra
            guard localEnd <= centralStart,
                  localEnd + (try long(offset + 20)) <= centralStart,
                  bytes[(local + 30)..<(local + 30 + localLength)] == bytes[(offset + 46)..<(offset + 46 + length)] else { throw failure() }
            let entrySize = try long(offset + 24)
            let isDirectory = path.hasSuffix("/") || unixType == 0x4000
            guard entrySize <= 128 * 1024 * 1024, !isDirectory || entrySize == 0 else { throw failure() }
            entries.append(Entry(path: path, range: localEnd..<(localEnd + (try long(offset + 20))),
                compression: compression, expanded: entrySize, crc: UInt(try long(offset + 16)),
                permissions: ((try long(offset + 38)) >> 16) & 0o777 == 0 ? 0o644 : ((try long(offset + 38)) >> 16) & 0o777, isDirectory: isDirectory))
            expanded += entrySize
            guard expanded <= 1024 * 1024 * 1024, try long(offset + 42) < offset else { throw failure() }
            offset = next
        }
        guard offset == centralEnd else { throw failure() }
        return entries
    }

    private static func failure() -> PluginError {
        .invalidState("插件 ZIP 无效或超出限制，请使用完整插件包（不支持符号链接、加密或 ZIP64）")
    }
}
