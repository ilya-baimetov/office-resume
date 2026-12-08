import AppKit

/// Automatic and planned recovery execute the same batch. A batch can partially
/// succeed, so its return alone never proves that a document opened.
func replayNamedEditorFiles(_ files: [URL], inventory: () throws -> Set<URL>,
                            openLocal: ([URL]) async throws -> Void, openCloud: (URL) async throws -> Void,
                            confirm: (Set<URL>) async throws -> Set<URL>,
                            retry: (URL) async throws -> Void) async throws -> Set<URL> {
    let requested = Set(files)
    guard !requested.isEmpty else { return [] }
    let initial = try inventory()
    let missing = requested.subtracting(initial)
    if missing.isEmpty { return initial }
    let ordered = Array(Set(files.filter { missing.contains($0) })).sorted { $0.absoluteString < $1.absoluteString }
    let local = ordered.filter(\.isFileURL)
    if !local.isEmpty {
        do { try await openLocal(local) }
        catch is CancellationError { throw CancellationError() }
        catch { /* Confirm each file before retrying a partially accepted batch. */ }
    }
    for cloud in ordered where !cloud.isFileURL {
        try Task.checkCancellation()
        do { try await openCloud(cloud) }
        catch is CancellationError { throw CancellationError() }
        catch { /* Retry only files without an acknowledged open. */ }
    }
    let afterBatch = try await confirm(requested)
    let unresolved = ordered.filter { !afterBatch.contains($0) }
    var afterRetry = afterBatch
    for file in unresolved {
        try Task.checkCancellation()
        guard !afterRetry.contains(file) else { continue }
        do { try await retry(file) }
        catch is CancellationError { throw CancellationError() }
        catch { /* Leave this entry unresolved and continue checking other files. */ }
        afterRetry = try inventory()
    }
    if unresolved.isEmpty || requested.isSubset(of: afterRetry) { return afterRetry }
    return try await confirm(requested)
}
