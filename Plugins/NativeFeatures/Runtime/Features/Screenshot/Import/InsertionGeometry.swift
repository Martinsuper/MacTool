#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit

/// Pure geometry for the trigger-time insertion snapshot. Kept separate from
/// the canvas view so it can be unit-tested without AppKit interaction.
enum InsertionGeometry {
    /// Existing editor rule: fit inside the captured canvas with a ≤360pt cap.
    static func fittedSize(for imageSize: CGSize, canvasBounds: CGRect) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let maxWidth = min(max(24, canvasBounds.width - 16), 360)
        let maxHeight = min(max(24, canvasBounds.height - 16), 360)
        let scale = min(1, maxWidth / imageSize.width, maxHeight / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    /// The anchor comes from the snapshot; the clamp uses current document
    /// bounds. Neither mouse position nor viewport scroll is re-read here.
    static func insertionRect(
        size: CGSize,
        anchor: EditorInsertionPlacement.Anchor,
        canvasBounds: CGRect,
        currentBounds: CGRect
    ) -> CGRect {
        let center: CGPoint
        switch anchor {
        case .point(let point):
            center = point
        case .center:
            center = CGPoint(x: canvasBounds.midX, y: canvasBounds.midY)
        }
        let origin = CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
        return clampedRect(CGRect(origin: origin, size: size), in: currentBounds)
    }

    static func clampedRect(_ rect: CGRect, in bounds: CGRect) -> CGRect {
        let margin: CGFloat = 8
        var result = rect
        let available = bounds.insetBy(dx: margin, dy: margin)

        if result.width <= available.width {
            result.origin.x = min(max(result.minX, available.minX), available.maxX - result.width)
        } else {
            result.origin.x = bounds.midX - result.width / 2
        }

        if result.height <= available.height {
            result.origin.y = min(max(result.minY, available.minY), available.maxY - result.height)
        } else {
            result.origin.y = bounds.midY - result.height / 2
        }

        return result
    }
}

#endif
