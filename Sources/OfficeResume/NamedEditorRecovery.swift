import AppKit

/// Automatic and planned recovery execute the same batch. A batch can partially
/// succeed, so its return alone never proves that a document opened.
func replayNamedEditorFiles(_ files: [URL], inventory: () throws -> Set<URL>,
                            waitForInventory: (() async throws -> Void)? = nil,
                            openLocal: ([URL]) async throws -> Void, openCloud: ([URL]) async throws -> Void,
                            confirm: (Set<URL>) async throws -> Set<URL>,
                            retry: ([URL]) async throws -> Void, metrics: RecoveryMetrics? = nil) async throws -> Set<URL> {
    let requested = Set(files)
    guard !requested.isEmpty else { return [] }
    let initial: Set<URL>
    do { initial = try inventory() }
    catch let error as WindowEnumerationFailure where error.mayRecover {
        // A new process can still be bringing up its Accessibility server.
        // Confirm the inventory once more before dispatching any file opens.
        guard let waitForInventory else { throw error }
        try await waitForInventory()
        try Task.checkCancellation()
        initial = try inventory()
    }
    let missing = requested.subtracting(initial)
    if missing.isEmpty { return initial }
    let ordered = Array(Set(files.filter { missing.contains($0) })).sorted { $0.absoluteString < $1.absoluteString }
    func confirmBatch() async throws -> Set<URL> {
        let started = ContinuousClock.now
        defer { metrics?.add(\.confirmation, since: started) }
        return try await confirm(requested)
    }
    do {
        let started = ContinuousClock.now
        defer { metrics?.add(\.dispatch, since: started) }
        let local = ordered.filter(\.isFileURL)
        if !local.isEmpty {
            do { try await openLocal(local) }
            catch is CancellationError { throw CancellationError() }
            catch { /* Confirm each file before retrying a partially accepted batch. */ }
        }
        let cloud = ordered.filter { !$0.isFileURL }
        if !cloud.isEmpty {
            try Task.checkCancellation()
            do { try await openCloud(cloud) }
            catch is CancellationError { throw CancellationError() }
            catch { /* Retry only files without an acknowledged open. */ }
        }
    }
    let afterBatch = try await confirmBatch()
    let unresolved = ordered.filter { !afterBatch.contains($0) }
    if unresolved.isEmpty { return afterBatch }
    try Task.checkCancellation()
    do {
        for _ in unresolved { metrics?.retried() }
        let started = ContinuousClock.now
        defer { metrics?.add(\.dispatch, since: started) }
        try await retry(unresolved)
    } catch is CancellationError { throw CancellationError() }
    catch { /* Confirm partial success before reporting a missed file. */ }
    return try await confirmBatch()
}
