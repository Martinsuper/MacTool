import Foundation
@testable import MacTool
import XCTest

final class PluginArchiveInstallerTests: XCTestCase {
    func testExtractsOrdinaryPluginZip() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let package = temp.appendingPathComponent("fixture.mactool-plugin")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: package.appendingPathComponent("manifest.json"))
        try Data("{}".utf8).write(to: package.appendingPathComponent("integrity.json"))
        let archive = temp.appendingPathComponent("fixture.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", package.path, archive.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let extracted = try PluginArchiveInstaller.extract(archive, to: temp.appendingPathComponent("extracted"))
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("manifest.json")), Data("{}".utf8))
    }

    func testRejectsTraversalSymlinksAndOversizedEntries() throws {
        for name in ["../outside", "/outside", "dir/../../outside", "dir\\outside", "dir/./outside"] {
            XCTAssertThrowsError(try PluginArchiveInstaller.validate(zip(name: name)))
        }
        XCTAssertThrowsError(try PluginArchiveInstaller.validate(zip(name: "link", mode: 0xa1ff)))
        XCTAssertThrowsError(try PluginArchiveInstaller.validate(zip(name: "huge", expanded: 2_000_000_000)))
        XCTAssertNoThrow(try PluginArchiveInstaller.validate(zip(name: "plugin/file")))
    }

    func testRejectsMismatchedLocalPathAndTruncatedHeaders() throws {
        var archive = zip(name: "safe")
        archive[30] = 47 // local name must match the validated central name
        XCTAssertThrowsError(try PluginArchiveInstaller.validate(archive))
        for count in [0, 1, 21, 30, 45] {
            XCTAssertThrowsError(try PluginArchiveInstaller.validate(Data(archive.prefix(count))))
        }
    }

    func testRejectsCorruptChecksumAndEmptyDeflateStream() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        var corrupt = zip(name: "payload")
        let central = 30 + "payload".utf8.count
        corrupt[central + 16] = 1
        let checksum = temp.appendingPathComponent("checksum.zip")
        try corrupt.write(to: checksum)
        XCTAssertThrowsError(try PluginArchiveInstaller.extract(checksum, to: temp.appendingPathComponent("checksum")))
        var empty = zip(name: "payload", expanded: 1)
        empty[8] = 8
        empty[central + 10] = 8
        let deflate = temp.appendingPathComponent("empty.zip")
        try empty.write(to: deflate)
        XCTAssertThrowsError(try PluginArchiveInstaller.extract(deflate, to: temp.appendingPathComponent("empty")))
    }

    private func zip(name: String, mode: UInt32 = 0x81a4, expanded: UInt32 = 0) -> Data {
        var data = Data()
        func append(_ value: UInt32, bytes: Int) {
            for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * shift))) }
        }
        let nameBytes = Data(name.utf8)
        append(0x04034b50, bytes: 4)
        for value in [UInt32(20), 0, 0, 0, 0] { append(value, bytes: 2) }
        for value in [UInt32(0), 0, expanded] { append(value, bytes: 4) }
        append(UInt32(nameBytes.count), bytes: 2); append(0, bytes: 2); data.append(nameBytes)
        let central = data.count
        append(0x02014b50, bytes: 4)
        for value in [UInt32(0x0314), 20, 0, 0, 0, 0] { append(value, bytes: 2) }
        for value in [UInt32(0), 0, expanded] { append(value, bytes: 4) }
        append(UInt32(nameBytes.count), bytes: 2)
        for _ in 0..<4 { append(0, bytes: 2) }
        append(mode << 16, bytes: 4); append(0, bytes: 4); data.append(nameBytes)
        let centralSize = data.count - central
        append(0x06054b50, bytes: 4)
        for value in [UInt32(0), 0, 1, 1] { append(value, bytes: 2) }
        append(UInt32(centralSize), bytes: 4); append(UInt32(central), bytes: 4); append(0, bytes: 2)
        return data
    }
}
