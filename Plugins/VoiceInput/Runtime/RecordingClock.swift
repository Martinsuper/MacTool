import Foundation
struct RecordingClock {
    var startedAt: TimeInterval?
    func seconds(at now: TimeInterval) -> Int {
        guard let startedAt else { return 0 }
        return max(0, Int((now - startedAt).rounded(.down)))
    }
}
