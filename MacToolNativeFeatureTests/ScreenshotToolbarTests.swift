import AppKit
@testable import NativeFeatureRuntime
import XCTest

final class ScreenshotToolbarTests: XCTestCase {
    func testDefaultKeepsAllActionsAndCustomLayoutsRoundTrip() {
        let layout = ToolbarLayout.default
        XCTAssertEqual(layout.primary.count, 14)
        XCTAssertEqual(layout.primary.suffix(4), [.pin, .save, .close, .confirm])
        XCTAssertEqual(layout.more.count, 16)
        XCTAssertTrue(layout.side.isEmpty)
        XCTAssertEqual(Set(layout.primary + layout.more), Set(ToolbarItemID.allCases))
        XCTAssertEqual(ToolbarLayout(dictionary: layout.dictionary).normalized(), layout)

        let legacy = ToolbarLayout(
            primary: [.rectangle, .ellipse, .line, .arrow, .pen, .marker, .spotlight, .mosaic, .eraser,
                      .numbered, .text, .emoji, .insertImage, .colorPicker, .magnifier, .rotate, .beautify,
                      .qrCode, .ocr, .screenshotTranslate, .undo, .redo, .moveSelection],
            side: [.scrollCapture, .upload, .save, .pin, .record, .close, .confirm], hidden: []
        )
        XCTAssertEqual(legacy.normalized(), layout)
        var custom = legacy
        custom.hidden = [custom.side.removeFirst()]
        var dictionary = custom.dictionary
        dictionary.removeValue(forKey: "more")
        XCTAssertEqual(ToolbarLayout(dictionary: dictionary).normalized(), custom)
    }

    @MainActor
    func testMoreSharesActionStateAndRestoresToolOptions() throws {
        let host = SelectionView(frame: NSRect(x: 0, y: 0, width: 1120, height: 636))
        let editor = try makeEditor(in: host, selection: NSRect(x: 166, y: 238, width: 788, height: 312))
        defer { editor.tearDown() }
        let main = try XCTUnwrap(editor.toolbarView)
        let more = try XCTUnwrap(main.moreButton)
        let grid = try XCTUnwrap(editor.moreToolbarView)
        XCTAssertNil(editor.sideToolbarView)
        XCTAssertNil(grid.superview)
        XCTAssertEqual(main.frame(for: .confirm)?.size, main.frame(for: .close)?.size)
        XCTAssertEqual(editor.toolbarItemFrameInHost(for: .insertImage), more.convert(more.bounds, to: host))
        editor.selectTool(.arrow)
        let options = try XCTUnwrap(editor.subToolbarView)
        editor.updateHistoryButtons(canUndo: true, canRedo: false)
        more.performClick(nil)
        XCTAssertTrue(editor.isMoreOpen)
        XCTAssertTrue(options.isHidden)
        XCTAssertTrue(more.isSelected)
        let redo = try button(.redo, in: grid)
        XCTAssertFalse(redo.isEnabled)
        XCTAssertTrue(editor.dismissMore())
        XCTAssertFalse(options.isHidden)
        XCTAssertFalse(editor.dismissMore())
        editor.updateHistoryButtons(canUndo: false, canRedo: true)
        more.performClick(nil)
        XCTAssertTrue(redo.isEnabled)
        try button(.marker, in: grid).performClick(nil)
        XCTAssertEqual(editor.activeTool, .marker)
        XCTAssertFalse(editor.isMoreOpen)
        XCTAssertFalse(more.isSelected)
        XCTAssertFalse(try XCTUnwrap(editor.subToolbarView).isHidden)
    }

    @MainActor
    func testGridAndToolbarStayTogetherAtEdges() throws {
        let host = SelectionView(frame: NSRect(x: 0, y: 0, width: 1120, height: 636))
        let editor = try makeEditor(in: host, selection: .zero)
        defer { editor.tearDown() }
        let main = try XCTUnwrap(editor.toolbarView)
        let grid = try XCTUnwrap(editor.moreToolbarView)
        editor.toggleMore()
        for selection in [
            NSRect(x: 166, y: 238, width: 788, height: 312),
            NSRect(x: 8, y: 256, width: 110, height: 68),
            NSRect(x: 418, y: 22, width: 682, height: 338),
            NSRect(x: 20, y: 110, width: 375, height: 180),
            NSRect(x: 10, y: 142, width: 1100, height: 370),
            host.bounds
        ] {
            editor.selectionViewRect = selection
            editor.repositionFloatingChrome()
            for box in [main.frame, grid.frame] {
                XCTAssertTrue(host.bounds.insetBy(dx: 8, dy: 8).contains(box))
                if selection != host.bounds { XCTAssertFalse(selection.intersects(box)) }
            }
            XCTAssertFalse(grid.frame.intersects(main.frame))
            XCTAssertEqual(grid.frame.midY > main.frame.midY, main.frame.midY > selection.midY)
        }
        XCTAssertEqual(grid.frame.height, main.frame.height)
        XCTAssertNil(try button(.marker, in: grid).caption)
        for item in ToolbarLayout.default.more {
            XCTAssertTrue(grid.bounds.contains(try XCTUnwrap(grid.frame(for: item))))
        }
        editor.selectionViewRect = NSRect(x: 100, y: 305, width: 400, height: 130)
        editor.repositionFloatingChrome()
        XCTAssertNotNil(try button(.marker, in: grid).caption)
        XCTAssertGreaterThan(grid.frame.height, main.frame.height)
    }

    @MainActor
    private func button(_ id: ToolbarItemID, in toolbar: EditorToolbarView) throws -> ToolButton {
        try XCTUnwrap(toolbar.subviews.compactMap { $0 as? ToolButton }.first { $0.frame == toolbar.frame(for: id) })
    }

    @MainActor
    private func makeEditor(in host: SelectionView, selection: NSRect) throws -> EditWindowController {
        let editor = EditWindowController(
            captureRect: selection, screen: try XCTUnwrap(NSScreen.main), selectionRect: selection,
            selectionViewRect: selection, hostSelectionView: host, onComplete: { _ in }
        )
        editor.showToolbar(layout: .default)
        return editor
    }
}
