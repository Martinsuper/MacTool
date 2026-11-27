import Foundation
@testable import MacTool
import XCTest

final class DiagnosticsReportTests: XCTestCase {
    func testTextListsVersionPermissionsAndDatabaseSize() {
        let text = DiagnosticsReport.text(
            appVersion: "1.0.6",
            build: "7",
            macOSVersion: "14.5 (23F79)",
            accessibility: true,
            inputMonitoring: false,
            screenRecording: true,
            clipboardDatabaseBytes: 1_572_864,
            generatedAt: Date(timeIntervalSince1970: 1_764_000_000),
            timeZone: TimeZone(secondsFromGMT: 8 * 60 * 60)!
        )

        XCTAssertEqual(text, """
        MacTool 诊断信息
        生成时间：2025-11-25 00:00:00
        App 版本：1.0.6 (7)
        macOS 版本：14.5 (23F79)
        辅助功能：已授权
        输入监控：未授权
        屏幕录制：已授权
        剪贴板数据库：1.5 MB
        """)
    }

    func testTextOmitsEmptyBuildNumber() {
        let text = DiagnosticsReport.text(
            appVersion: "1.0.6",
            build: "",
            macOSVersion: "14.5",
            accessibility: false,
            inputMonitoring: false,
            screenRecording: false,
            clipboardDatabaseBytes: 0
        )

        XCTAssertTrue(text.contains("App 版本：1.0.6\n"), text)
        XCTAssertTrue(text.contains("剪贴板数据库：0 B"), text)
        XCTAssertEqual(text.components(separatedBy: "\n").count, 8)
    }

    func testSizeDescriptionUsesBinaryUnits() {
        XCTAssertEqual(DiagnosticsReport.sizeDescription(bytes: 0), "0 B")
        XCTAssertEqual(DiagnosticsReport.sizeDescription(bytes: 512), "512 B")
        XCTAssertEqual(DiagnosticsReport.sizeDescription(bytes: 1_536), "1.5 KB")
        XCTAssertEqual(DiagnosticsReport.sizeDescription(bytes: 1_572_864), "1.5 MB")
        XCTAssertEqual(DiagnosticsReport.sizeDescription(bytes: 4_404_019_200), "4.1 GB")
    }

    @MainActor
    func testPersistentByteCountIncludesWriteAheadLog() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "MacToolByteCount-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let database = directory.appending(path: "ClipboardLibrary.sqlite")
        let writeAheadLog = directory.appending(path: "ClipboardLibrary.sqlite-wal")
        XCTAssertTrue(FileManager.default.createFile(atPath: database.path,
                                                    contents: Data(repeating: 0, count: 100)))
        XCTAssertTrue(FileManager.default.createFile(atPath: writeAheadLog.path,
                                                    contents: Data(repeating: 0, count: 24)))

        XCTAssertEqual(ClipboardLibrary.persistentByteCount(directory: directory), 124)
    }
}
