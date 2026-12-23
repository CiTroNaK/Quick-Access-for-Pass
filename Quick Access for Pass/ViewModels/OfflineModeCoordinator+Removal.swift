import Foundation

extension OfflineModeCoordinator {
    /// Runs `operation`, then `onOfflineCopiesRemoved` when `removes` is set, also when it threw:
    /// a removal may have committed before a later failure or cancellation. The hook lets memory
    /// caches drop values read from copies that may be gone.
    func notifyingRemoval(if removes: Bool = true, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
        } catch {
            if removes { await onOfflineCopiesRemoved?() }
            throw error
        }
        if removes { await onOfflineCopiesRemoved?() }
    }
}
