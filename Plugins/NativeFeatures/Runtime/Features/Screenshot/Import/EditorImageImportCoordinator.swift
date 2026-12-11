#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import Foundation

/// Owns at most one import per editor window. Every result is gated by a
/// generation token so a late decode can never touch a closed editor or a
/// newer import. The small state is lock-protected because the owning window
/// controller is a plain AppKit class, not a MainActor-isolated type.
final class EditorImageImportCoordinator {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var acceptsImports = true
    private let loader: BackgroundImageLoader

    init(loader: BackgroundImageLoader = .shared) {
        self.loader = loader
    }

    deinit { task?.cancel() }

    var canBegin: Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptsImports && task == nil
    }

    @discardableResult
    func begin(
        source: ImageImportSource,
        placement: EditorInsertionPlacement,
        onResult: @escaping (Result<DecodedImage, ImageImportError>) -> Void
    ) -> Bool {
        lock.lock()
        guard acceptsImports, task == nil else {
            lock.unlock()
            return false
        }
        let id = UUID()
        generation = id
        lock.unlock()

        let request = ImageImportRequest(
            id: id,
            source: source,
            displayName: nil,
            canvasBounds: placement.canvasBounds
        )
        PhotoImportInstrumentation.shared.record(
            "editor_import_triggered",
            fields: ["id": id.uuidString, "source": source.kind, "geometry": placement.geometryVersion.uuidString]
        )

        let newTask = Task(priority: .userInitiated) { [weak self] in
            do {
                let decoded = try await loader.decode(request)
                try Task.checkCancellation()
                await MainActor.run {
                    guard let self, self.isCurrent(id) else { return }
                    self.clearTask()
                    onResult(.success(decoded))
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.isCurrent(id) else { return }
                    self.clearTask()
                    onResult(.failure(.cancelled))
                }
            } catch let error as ImageImportError {
                await MainActor.run {
                    guard let self, self.isCurrent(id) else { return }
                    self.clearTask()
                    onResult(.failure(error))
                }
            } catch {
                await MainActor.run {
                    guard let self, self.isCurrent(id) else { return }
                    self.clearTask()
                    onResult(.failure(.unreadableSource))
                }
            }
        }

        lock.lock()
        task = newTask
        lock.unlock()
        return true
    }

    func cancelForTearDown() {
        lock.lock()
        acceptsImports = false
        generation = UUID()
        task?.cancel()
        task = nil
        lock.unlock()
        PhotoImportInstrumentation.shared.record("image_import_cancel_requested")
    }

    private func isCurrent(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptsImports && generation == id
    }

    private func clearTask() {
        lock.lock()
        task = nil
        lock.unlock()
    }
}

#endif
