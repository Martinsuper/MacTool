#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import Foundation
import OSLog

struct PhotoImportEvent: Equatable {
    let name: String
    let fields: [String: String]
}

protocol PhotoImportLogSink: AnyObject {
    func record(_ event: PhotoImportEvent)
}

/// Thin signpost/log facade. Test code can attach a sink and assert event
/// order without Instruments; production logs never include paths or pixels.
final class PhotoImportInstrumentation: @unchecked Sendable {
    static let shared = PhotoImportInstrumentation()

    private let logger = Logger(subsystem: "com.mactool.MacTool", category: "PhotoImport")
    private let signposter = OSSignposter(logHandle: OSLog(subsystem: "com.mactool.MacTool", category: "PhotoImport"))
    private let lock = NSLock()
    private weak var sink: PhotoImportLogSink?

    func setSink(_ sink: PhotoImportLogSink?) {
        lock.lock()
        self.sink = sink
        lock.unlock()
    }

    func record(_ name: StaticString, fields: [String: String] = [:]) {
        signposter.emitEvent(name)
        logger.debug("\(name, privacy: .public)")
        lock.lock()
        let sink = self.sink
        lock.unlock()
        sink?.record(PhotoImportEvent(name: name.description, fields: fields))
    }
}

#endif
