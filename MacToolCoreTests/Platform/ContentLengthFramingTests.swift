//
// ContentLengthFramingTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T16 帧解析与串行编码测试（docs/plugin-sdk-protocol.md 第 6、13 节）：
// - 正例：单帧、多帧粘包、中文/Emoji 的 UTF-8 字节计数往返、逐字节与
//   穷举切分点（含 CRLF 中断与多字节正文切断）的半帧、残片留待下次 append；
// - 负例结构化错误：超长头、超限正文、重复/缺失 Content-Length、负/零/
//   非数字/带加号/空白/前导零非法长度、空格规范、非 ASCII、日志污染
//   （前导/帧间/帧头中）、半帧 EOF 与毒化状态；
// - 并发：TaskGroup 高并发经 actor 写入后由 reader 完整解回，无交错无丢失；
//   全程零真实睡眠，并用 ResourceCounter 核验任务资源归零。
//

import ExtensionTransport
import Foundation
import PluginSDK
import XCTest

final class ContentLengthFramingTests: XCTestCase {
    // MARK: 辅助

    private func manualFrame(_ body: [UInt8]) -> Data {
        var data = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        data.append(contentsOf: body)
        return data
    }

    private func manualFrame(_ body: String) -> Data {
        manualFrame(Array(body.utf8))
    }

    private func rawFrame(header: String, body: String = "{}") -> Data {
        Data("\(header)\r\n\r\n\(body)".utf8)
    }

    private func drain(_ reader: inout ContentLengthFrameReader) throws -> [Data] {
        var frames: [Data] = []
        while let frame = try reader.nextFrame() { frames.append(frame) }
        return frames
    }

    private func feed(
        _ reader: inout ContentLengthFrameReader, _ data: Data
    ) throws -> [Data] {
        try reader.append(data)
        return try drain(&reader)
    }

    private func assertRejected(
        _ expected: FramingError,
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        do {
            try operation()
            XCTFail("应当以 \(expected) 拒绝", file: file, line: line)
        } catch let error as FramingError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    private func assertRejected(
        matching predicate: (FramingError) -> Bool,
        _ description: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        do {
            try operation()
            XCTFail("应当拒绝（\(description)）", file: file, line: line)
        } catch let error as FramingError {
            XCTAssertTrue(predicate(error), "错误不匹配（\(description)）：\(error)",
                          file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    // MARK: 正例与往返

    func testSingleFrameRoundTrip() throws {
        var reader = ContentLengthFrameReader()
        let body = #"{"jsonrpc":"2.0","id":"h-1","method":"plugin.health","params":{}}"#
        let frames = try feed(&reader, manualFrame(body))
        XCTAssertEqual(frames, [Data(body.utf8)])
        XCTAssertTrue(reader.isAtFrameBoundary)
        XCTAssertNil(try reader.nextFrame())
    }

    func testWriterEncodesCanonicalFrameAndReaderRoundTrips() throws {
        let body = #"{"text":"hello"}"#
        let encoded = try ContentLengthFrameWriter.encode(body: Data(body.utf8))
        XCTAssertEqual(encoded, manualFrame(body))
        var reader = ContentLengthFrameReader()
        XCTAssertEqual(try feed(&reader, encoded), [Data(body.utf8)])
    }

    func testMultipleFramesCoalescedInSingleAppend() throws {
        var reader = ContentLengthFrameReader()
        let bodies = ["{}", "{\"a\":1}", "{\"b\":\"x\"}"]
        var wire = Data()
        for body in bodies { wire.append(manualFrame(body)) }
        XCTAssertEqual(try feed(&reader, wire), bodies.map { Data($0.utf8) })
        try reader.finishAtEOF()
    }

    func testUTF8ByteCountForChineseAndEmoji() throws {
        let body = "{\"text\":\"你好，世界🌍🚀\"}"
        let utf8Count = Array(body.utf8).count
        XCTAssertNotEqual(utf8Count, body.count, "字节数必须区别于字符数")
        let encoded = try ContentLengthFrameWriter.encode(body: body)
        let expectedHeader = "Content-Length: \(utf8Count)\r\n\r\n"
        XCTAssertEqual(
            Data(encoded.prefix(Array(expectedHeader.utf8).count)),
            Data(expectedHeader.utf8)
        )
        XCTAssertEqual(encoded, manualFrame(body))
        var reader = ContentLengthFrameReader()
        XCTAssertEqual(try feed(&reader, encoded), [Data(body.utf8)])
    }

    func testCaseInsensitiveHeaderNameAccepted() throws {
        for name in ["content-length", "CONTENT-LENGTH", "CoNtEnT-LeNgTh"] {
            var reader = ContentLengthFrameReader()
            let wire = rawFrame(header: "\(name): 5", body: "hello")
            XCTAssertEqual(try feed(&reader, wire), [Data("hello".utf8)], name)
        }
    }

    func testLeftoverPartialNextFrameRetained() throws {
        var reader = ContentLengthFrameReader()
        let first = manualFrame("{}")
        let second = manualFrame("{\"second\":true}")
        var wire = first
        wire.append(second.prefix(3))
        XCTAssertEqual(try feed(&reader, wire), [Data("{}".utf8)])
        XCTAssertNil(try reader.nextFrame())
        XCTAssertEqual(try feed(&reader, Data(second.dropFirst(3))), [Data("{\"second\":true}".utf8)])
    }

    // MARK: 半帧边界

    func testByteByByteFeedingAcrossHeaderCRLFAndMultibyteBody() throws {
        let counter = ResourceCounter()
        counter.acquire(.task, identifier: "byte-reader")
        defer {
            counter.release(.task, identifier: "byte-reader")
            assertNoLeaks(counter)
        }
        var reader = ContentLengthFrameReader()
        let bodies = ["{\"t\":\"你好🌍\"}", "{}"]
        var wire = Data()
        for body in bodies { wire.append(manualFrame(body)) }
        var received: [Data] = []
        for byte in wire {
            try reader.append(Data([byte]))
            received.append(contentsOf: try drain(&reader))
            XCTAssertLessThanOrEqual(received.count, bodies.count)
        }
        XCTAssertEqual(received, bodies.map { Data($0.utf8) })
        try reader.finishAtEOF()
    }

    func testEverySplitPointOfAFrame() throws {
        let body = "{\"t\":\"你好🌍x\"}"
        let wire = manualFrame(body)
        for split in 0...wire.count {
            var reader = ContentLengthFrameReader()
            var received = try feed(&reader, Data(wire.prefix(split)))
            if split < wire.count {
                XCTAssertTrue(received.isEmpty, "切分点 \(split) 不应提前吐帧")
                XCTAssertNil(try reader.nextFrame(), "切分点 \(split)")
            }
            received.append(contentsOf: try feed(&reader, Data(wire.dropFirst(split))))
            XCTAssertEqual(received, [Data(body.utf8)], "切分点 \(split)")
        }
    }

    func testCRLFAndTerminatorSplitAcrossAppends() throws {
        var reader = ContentLengthFrameReader()
        for chunk in ["Content-Length: 5\r", "\n", "\r", "\nhel"] {
            try reader.append(Data(chunk.utf8))
            XCTAssertNil(try reader.nextFrame(), chunk)
        }
        try reader.append(Data("lo".utf8))
        XCTAssertEqual(try reader.nextFrame(), Data("hello".utf8))
    }

    // MARK: 头部与长度负例

    func testHeaderTooLargeCustomAndDefaultLimits() {
        var custom = ContentLengthFrameReader(maxHeaderBytes: 16, maxBodyBytes: 64)
        assertRejected(.headerTooLarge(limit: 16, observed: 17)) {
            try custom.append(Data("Content-Length: 5".utf8))
        }
        var standard = ContentLengthFrameReader()
        let oversized = "Content-Length: " + String(
            repeating: "9", count: ProtocolQuotas.maxHeaderBytes + 1
        )
        assertRejected(matching: { error in
            guard case .headerTooLarge(let limit, let observed) = error else { return false }
            return limit == ProtocolQuotas.maxHeaderBytes && observed > limit
        }, "默认头部上限") {
            try standard.append(Data("\(oversized)\r\n\r\n{}".utf8))
        }
    }

    func testBodyExceedingLimitRejectedAtHeaderBeforeBodyArrives() {
        var reader = ContentLengthFrameReader(maxHeaderBytes: 64, maxBodyBytes: 10)
        assertRejected(.contentLengthExceedsLimit(declared: 11, limit: 10)) {
            _ = try feed(&reader, Data("Content-Length: 11\r\n\r\n".utf8))
        }
        XCTAssertTrue(reader.hasFailed)
    }

    func testBodyExactlyAtLimitAccepted() throws {
        var reader = ContentLengthFrameReader(maxHeaderBytes: 64, maxBodyBytes: 5)
        XCTAssertEqual(
            try feed(&reader, manualFrame("hello")), [Data("hello".utf8)]
        )
        let encoded = try ContentLengthFrameWriter.encode(body: "hello", maxBodyBytes: 5)
        XCTAssertEqual(encoded, manualFrame("hello"))
    }

    func testDuplicateContentLengthRejected() {
        for wire in [
            "Content-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
            "Content-Length: 5\r\nCONTENT-LENGTH: 5\r\n\r\nhello"
        ] {
            var reader = ContentLengthFrameReader()
            assertRejected(.duplicateContentLength) {
                _ = try feed(&reader, Data(wire.utf8))
            }
        }
    }

    func testMissingContentLengthRejected() {
        var reader = ContentLengthFrameReader()
        assertRejected(.missingContentLength) {
            _ = try feed(&reader, Data("\r\n\r\n{}".utf8))
        }
    }

    func testIllegalContentLengthValuesRejected() {
        let cases: [(header: String, expected: FramingError)] = [
            ("Content-Length: -1", .invalidContentLength("-1")),
            ("Content-Length: 0", .zeroContentLength),
            ("Content-Length: abc", .invalidContentLength("abc")),
            ("Content-Length: +5", .invalidContentLength("+5")),
            ("Content-Length: ", .invalidContentLength("")),
            ("Content-Length: 5a", .invalidContentLength("5a")),
            ("Content-Length: 1.5", .invalidContentLength("1.5")),
            ("Content-Length:  5", .invalidContentLength(" 5")),
            ("Content-Length: 5 ", .invalidContentLength("5 ")),
            ("Content-Length: 05", .invalidContentLength("05")),
            (
                "Content-Length: 99999999999999999999999999",
                .invalidContentLength("99999999999999999999999999")
            )
        ]
        for testCase in cases {
            var reader = ContentLengthFrameReader()
            assertRejected(testCase.expected) {
                _ = try feed(&reader, rawFrame(header: testCase.header))
            }
        }
    }

    func testCanonicalHeaderSpacingEnforced() {
        let cases: [(wire: String, expected: FramingError)] = [
            ("Content-Length:5\r\n\r\nhello", .invalidContentLength("5")),
            ("Content-Length:\t5\r\n\r\nhello", .invalidContentLength("\t5")),
            (
                "Content-Length : 5\r\n\r\nhello",
                .logPollution("Content-Length : 5")
            ),
            (
                "Content-Length: 5\n\nhello",
                .invalidHeaderLine("Content-Length: 5")
            )
        ]
        for testCase in cases {
            var reader = ContentLengthFrameReader()
            assertRejected(testCase.expected) {
                _ = try feed(&reader, Data(testCase.wire.utf8))
            }
        }
    }

    func testNonASCIIAndControlBytesInHeaderRejected() {
        var chinese = ContentLengthFrameReader()
        assertRejected(.nonASCIIHeader) {
            _ = try feed(&chinese, Data("Contént-Length: 5\r\n\r\nhello".utf8))
        }
        var controlBytes = Array("Content-Length:".utf8)
        controlBytes.append(0x01)
        controlBytes.append(contentsOf: Array(" 5\r\n\r\nhello".utf8))
        var control = ContentLengthFrameReader()
        assertRejected(.invalidHeaderByte(0x01)) {
            _ = try feed(&control, Data(controlBytes))
        }
    }

    // MARK: 日志污染与未知头

    func testLeadingLogPollutionRejected() {
        for prefix in ["hello\n", "hello\r\n"] {
            var reader = ContentLengthFrameReader()
            let wire = Data(prefix.utf8) + manualFrame("{}")
            assertRejected(.logPollution("hello")) {
                _ = try feed(&reader, wire)
            }
        }
    }

    func testLogPollutionBetweenFramesRejectedAfterFirstFrame() throws {
        var reader = ContentLengthFrameReader()
        var wire = manualFrame("{}")
        wire.append(Data("hello\n".utf8))
        wire.append(manualFrame("{}"))
        try reader.append(wire)
        XCTAssertEqual(try reader.nextFrame(), Data("{}".utf8))
        assertRejected(.logPollution("hello")) {
            _ = try reader.nextFrame()
        }
    }

    func testMidHeaderGarbageAndUnknownHeaderRejected() {
        var garbage = ContentLengthFrameReader()
        assertRejected(.invalidHeaderLine("garbage")) {
            _ = try feed(
                &garbage,
                Data("Content-Length: 5\r\ngarbage\r\n\r\nhello".utf8)
            )
        }
        var unknown = ContentLengthFrameReader()
        assertRejected(.unexpectedHeader("X-Trace")) {
            _ = try feed(
                &unknown,
                Data("Content-Length: 5\r\nX-Trace: 1\r\n\r\nhello".utf8)
            )
        }
        var firstLineInfo = ContentLengthFrameReader()
        assertRejected(.logPollution("INFO: started")) {
            _ = try feed(
                &firstLineInfo,
                Data("INFO: started\r\nContent-Length: 2\r\n\r\n{}".utf8)
            )
        }
    }

    // MARK: EOF 与状态毒化

    func testEOFAtFrameBoundaryIsClean() throws {
        var empty = ContentLengthFrameReader()
        try empty.finishAtEOF()
        var drained = ContentLengthFrameReader()
        _ = try feed(&drained, manualFrame("{}"))
        try drained.finishAtEOF()
        try drained.finishAtEOF()
    }

    func testEOFWithPartialHeaderThrows() throws {
        var reader = ContentLengthFrameReader()
        try reader.append(Data("Content-Le".utf8))
        XCTAssertNil(try reader.nextFrame())
        assertRejected(.unfinishedBytesAtEOF(bufferedBytes: 10)) {
            try reader.finishAtEOF()
        }
    }

    func testEOFWithPartialBodyThrows() throws {
        var reader = ContentLengthFrameReader()
        try reader.append(Data("Content-Length: 5\r\n\r\nhe".utf8))
        XCTAssertEqual(reader.pendingBodyLength, 5)
        assertRejected(.incompleteBodyAtEOF(expectedBytes: 5, bufferedBytes: 2)) {
            try reader.finishAtEOF()
        }
    }

    func testEOFWithUndrainedCompleteFrameThrows() throws {
        var reader = ContentLengthFrameReader()
        try reader.append(manualFrame("hello"))
        assertRejected(.unfinishedBytesAtEOF(bufferedBytes: 5)) {
            try reader.finishAtEOF()
        }
    }

    func testReaderPoisonedAfterErrorAndClosedAfterEOF() throws {
        var poisoned = ContentLengthFrameReader()
        assertRejected(.invalidContentLength("abc")) {
            _ = try feed(&poisoned, rawFrame(header: "Content-Length: abc"))
        }
        XCTAssertTrue(poisoned.hasFailed)
        assertRejected(.invalidContentLength("abc")) {
            try poisoned.append(manualFrame("{}"))
        }

        var closed = ContentLengthFrameReader()
        _ = try feed(&closed, manualFrame("{}"))
        try closed.finishAtEOF()
        assertRejected(.readerAlreadyFinished) {
            try closed.append(manualFrame("{}"))
        }
        assertRejected(.readerAlreadyFinished) {
            _ = try closed.nextFrame()
        }
    }

    func testInvalidLimitsRejected() {
        var reader = ContentLengthFrameReader(maxHeaderBytes: 0, maxBodyBytes: 10)
        assertRejected(.invalidLimits(field: "maxHeaderBytes", value: 0)) {
            _ = try reader.nextFrame()
        }
        assertRejected(.invalidLimits(field: "maxBodyBytes", value: 0)) {
            _ = try ContentLengthFrameWriter.encode(body: "x", maxBodyBytes: 0)
        }
    }

    // MARK: 写入器校验与默认额度

    func testWriterRejectsEmptyAndOverLimitBodies() {
        assertRejected(.emptyBody) {
            _ = try ContentLengthFrameWriter.encode(body: Data())
        }
        assertRejected(.emptyBody) {
            _ = try ContentLengthFrameWriter.encode(body: "")
        }
        assertRejected(.bodyTooLarge(byteCount: 6, limit: 5)) {
            _ = try ContentLengthFrameWriter.encode(body: "hello!", maxBodyBytes: 5)
        }
    }

    func testDefaultQuotasMatchProtocolQuotas() async {
        let reader = ContentLengthFrameReader()
        XCTAssertEqual(reader.maxHeaderBytes, ProtocolQuotas.maxHeaderBytes)
        XCTAssertEqual(reader.maxBodyBytes, ProtocolQuotas.maxFrameBytes)
        let writer = ContentLengthFrameWriter { _ in }
        let writerLimit = await writer.maxBodyBytes
        XCTAssertEqual(writerLimit, ProtocolQuotas.maxFrameBytes)
    }

    // MARK: 并发写入防交错

    func testConcurrentWriterNeverInterleavesFrames() async throws {
        let counter = ResourceCounter()
        let buffer = LockedBuffer()
        let writer = ContentLengthFrameWriter { data in buffer.append(data) }
        let bodies: [Data] = (0..<48).map { index in
            let text = "{\"i\":\(index),\"pad\":\""
                + String(repeating: "x", count: index * 3 + 1) + "\"}"
            return Data(text.utf8)
        }
        for index in bodies.indices {
            counter.acquire(.task, identifier: "writer-\(index)")
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, body) in bodies.enumerated() {
                let identifier = "writer-\(index)"
                group.addTask {
                    try await writer.write(body: body)
                    counter.release(.task, identifier: identifier)
                }
            }
        }
        assertNoLeaks(counter)
        let writtenCount = await writer.writtenFrameCount
        XCTAssertEqual(writtenCount, bodies.count)

        var reader = ContentLengthFrameReader()
        let frames = try feed(&reader, buffer.data)
        XCTAssertEqual(frames.count, bodies.count)
        XCTAssertEqual(Set(frames), Set(bodies))
        try reader.finishAtEOF()
    }
}

/// 线程安全字节缓冲：每帧以整块 Data 原子追加，供串行写入器落盘替身使用。
private final class LockedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        bytes.append(contentsOf: data)
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return Data(bytes)
    }
}
