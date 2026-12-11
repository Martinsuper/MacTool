import Foundation
protocol VoiceConnection: AnyObject {
    var deviceIdentifier: String? { get }
    func connectAndSubscribe(scanTimeout: TimeInterval) async throws
    func writeCMD(_ data: Data) async throws
    func shutdown()
}

extension VoiceConnection {
    var deviceIdentifier: String? { nil }
}

struct VoiceCallbacks {
    var event: (Data) -> Void
    var audio: (Data) -> Void
    var lost: () -> Void
    var phase: (BLELink.Phase) -> Void
}
