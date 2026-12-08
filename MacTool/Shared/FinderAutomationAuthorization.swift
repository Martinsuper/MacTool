import AppKit
import ApplicationServices

/// Keep an unanswered system consent dialog off the main actor.
actor FinderAutomationAuthorization {
    static let shared = FinderAutomationAuthorization()

    func status(askUser: Bool = false) -> FinderAutomationStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let result = AEDeterminePermissionToAutomateTarget(
            target.aeDesc, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), askUser
        )
        return FinderAutomationStatus(result: result)
    }
}

enum FinderAutomationStatus: Equatable, Sendable {
    case checking, notRequested, granted, denied, finderNotRunning, unavailable(Int32)

    init(result: OSStatus) {
        switch result {
        case noErr: self = .granted
        case OSStatus(errAEEventWouldRequireUserConsent): self = .notRequested
        case OSStatus(errAEEventNotPermitted): self = .denied
        case OSStatus(procNotFound): self = .finderNotRunning
        default: self = .unavailable(result)
        }
    }

    var title: String {
        switch self {
        case .checking: "检测中"
        case .notRequested: "尚未授权"
        case .granted: "已授权"
        case .denied: "未授权"
        case .finderNotRunning: "Finder 未运行"
        case .unavailable: "检测失败"
        }
    }
}
