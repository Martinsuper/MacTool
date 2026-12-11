import CoreGraphics
import Foundation
@testable import NativeFeatureRuntime
import XCTest

final class ScreenshotCoreTests: XCTestCase {
    func testStitchKeepsOnlyNewRows() async throws {
        let top = try frame(start: 0)
        let next = try frame(start: 24)
        let builder = ScrollImageBuilder()
        guard case .appended(1) = await builder.append(top) else { return XCTFail("First frame was rejected") }
        guard case .unchanged = await builder.append(top) else { return XCTFail("Identical frame was appended") }
        guard case .appended(2) = await builder.append(next, expectedFraction: 0.25) else {
            return XCTFail("Overlapping frame was rejected")
        }
        let result = await builder.render()
        let image = try XCTUnwrap(result)
        XCTAssertEqual(image.width, 72)
        XCTAssertEqual(image.height, 120)
    }

    func testExternalServiceRequiresHTTPS() throws {
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("https://example.test/v1"))
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("http://localhost:11434/api/chat"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("http://example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://user:pw@example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://example.test/v1#hidden"))
    }

    private func frame(start: Int) throws -> CGImage {
        let width = 72
        let height = 96
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                for x in 0..<width {
                    let position = (y * width + x) * 4
                    let sequence = start + y
                    let shade = UInt8((sequence * 41 + sequence * sequence * 11 + x * 19) % 251)
                    for channel in 0...2 { bytes[position + channel] = shade }
                    bytes[position + 3] = 255
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }
}
