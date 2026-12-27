import AppKit
import XCTest

final class ImageImportFlowTests: XCTestCase {
    func testRealFilePickerInsertsImageAndUndoRedoRetainsIt() throws {
        continueAfterFailure = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-ui-import-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 5000, height: 5000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 5000, height: 5000))
        let representation = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(representation.representation(using: .png, properties: [:])).write(to: url)

        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-open-classic-editor", "-appLanguage", "en"]
        app.launch()
        let canvas = element("screenshot-editor-canvas", app)
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertEqual(canvas.value as? String, "0")
        element("capcap.toolbar.more", app).click()
        element("capcap.toolbar.insertImage", app).click()
        let fileItem = element("screenshot-insert-image-from-file", app)
        XCTAssertTrue(fileItem.waitForExistence(timeout: 3), app.debugDescription)
        fileItem.click()
        let picker = app.sheets["open-panel"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3), app.debugDescription)
        // Open Go to Folder directly, without routing a global key chord through the overlay.
        picker.typeKey("/", modifierFlags: [])
        let pathField = app.textFields["PathTextField"]
        XCTAssertTrue(pathField.waitForExistence(timeout: 6), app.debugDescription)
        UITestTextInput.paste(url.path, into: pathField)
        pathField.typeKey(.return, modifierFlags: [])
        let openButton = app.buttons["OKButton"]
        XCTAssertTrue(pathField.waitForNonExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: openButton)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        openButton.click()
        let inserted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: canvas)
        XCTAssertEqual(XCTWaiter.wait(for: [inserted], timeout: 15), .completed, app.debugDescription)
        // AX insertion is not proof that an asynchronous CA backing store
        // has presented pixels. Inspect a real window screenshot as well.
        let painted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let data = canvas.screenshot().image.tiffRepresentation,
                  let pixels = NSBitmapImageRep(data: data),
                  let color = pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            else { return false }
            return color.redComponent > color.greenComponent + 0.2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [painted], timeout: 3), .completed, "Imported magenta pixels must actually appear")
        element("capcap.toolbar.undo", app).click()
        XCTAssertEqual(canvas.value as? String, "0")
        element("capcap.toolbar.more", app).click()
        element("capcap.toolbar.redo", app).click()
        XCTAssertEqual(canvas.value as? String, "1")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "large-image-file-picker-inserted"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func element(_ identifier: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
