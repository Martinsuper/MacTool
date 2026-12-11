#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit

/// Keeps only each accepted page's new rows and a small sampling grid for matching.
actor ScrollImageBuilder {
    enum Result { case appended(Int), unchanged, noOverlap, limit }

    private struct Scan {
        let width: Int
        let height: Int
        let grid: [UInt8]

        init?(_ image: CGImage) {
            width = 48
            height = min(900, image.height)
            guard let gray = CGContext(data: nil, width: width, height: height,
                                       bitsPerComponent: 8, bytesPerRow: width,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let memory = gray.data else { return nil }
            gray.interpolationQuality = .low
            gray.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            grid = Array(UnsafeBufferPointer(start: memory.assumingMemoryBound(to: UInt8.self), count: width * height))
        }

        func error(against next: Scan, offset: Int) -> Double {
            let rows = height - offset
            let start = max(3, min(rows / 4, height / 8))
            let step = max(1, (rows - start) / 48)
            var error = 0
            var examined = 0
            guard start < rows - 2 else { return .infinity }
            for y in stride(from: start, to: rows - 2, by: step) {
                let previous = (y + offset) * width
                let upcoming = y * width
                for x in stride(from: 3, to: width - 5, by: 2) {
                    error += abs(Int(grid[previous + x]) - Int(next.grid[upcoming + x]))
                    examined += 1
                }
            }
            return examined == 0 ? .infinity : Double(error) / Double(examined)
        }
    }

    private var strips: [CGImage] = []
    private var reference: Scan?
    private var rows = 0
    private let maximumPixels = 24_000_000

    func append(_ image: CGImage, expectedFraction: Double? = nil) -> Result {
        guard let next = Scan(image) else { return .noOverlap }
        guard let first = strips.first, let previous = reference else {
            guard image.width * image.height <= maximumPixels else { return .limit }
            strips = [image]
            reference = next
            rows = image.height
            return .appended(1)
        }
        guard first.width == image.width, next.height == previous.height else { return .noOverlap }
        if previous.error(against: next, offset: 0) < 1.2 { return .unchanged }

        let search = 3...max(3, next.height * 86 / 100)
        let hint = expectedFraction.map { Double(next.height) * $0 }
        func score(_ offset: Int) -> Double {
            let visualError = previous.error(against: next, offset: offset)
            return visualError + (hint.map { abs(Double(offset) - $0) / Double(next.height) * 1.8 } ?? 0)
        }

        // Search all sampled rows so thin text baselines are not missed between coarse offsets.
        let best = search.map { ($0, score($0)) }.min { $0.1 < $1.1 }
        guard let (offset, confidence) = best, confidence < 12 else { return .noOverlap }
        let newRows = min(image.height, max(1, Int((Double(offset) * Double(image.height) / Double(next.height)).rounded())))
        guard (rows + newRows) * first.width <= maximumPixels, strips.count < 150 else { return .limit }

        let area = CGRect(x: 0, y: image.height - newRows, width: image.width, height: newRows)
        guard let clipped = image.cropping(to: area),
              let copy = Self.makeBitmap(width: image.width, height: newRows) else { return .noOverlap }
        copy.draw(clipped, in: CGRect(x: 0, y: 0, width: image.width, height: newRows))
        guard let strip = copy.makeImage() else { return .noOverlap }

        strips.append(strip)
        rows += newRows
        reference = next
        return .appended(strips.count)
    }

    func render() -> CGImage? {
        guard let first = strips.first else { return nil }
        guard strips.count > 1 else { return first }
        guard let canvas = Self.makeBitmap(width: first.width, height: rows) else { return nil }
        var y = rows
        for strip in strips {
            y -= strip.height
            canvas.draw(strip, in: CGRect(x: 0, y: y, width: strip.width, height: strip.height))
        }
        return canvas.makeImage()
    }

    private static func makeBitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

#endif
