import Foundation

/// Keeps the main actor available while the bounded host shutdown drains.
@MainActor
final class PluginTerminationBarrier {
    private(set) var isPending = false
    func begin(
        shutdown: @escaping @Sendable () async -> Void,
        reply: @escaping @MainActor () -> Void
    ) {
        guard !isPending else { return }
        isPending = true
        Task {
            await shutdown()
            isPending = false
            reply()
        }
    }
}
