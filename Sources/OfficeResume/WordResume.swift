import AppKit
import CryptoKit
import Darwin

private struct CaptureManifest: Decodable {
    let version: Int
    let generation: String
    let documents: [CapturedDocument]
}

private struct CapturedDocument: Decodable {
    let ordinal: Int
    let name, filename, sha256: String
    let original, originalSHA256: String?
    let left, top, width, height: Double
    let state: Int
}

struct LiveWindow: Codable, Equatable {
    let launch: Double
    let number: Int
}

struct WindowReceipt: Codable {
    let path: String
    let window: LiveWindow
}

struct AttachmentAttempt: Codable {
    let id: UUID
    let target: WindowReceipt

    var proofName: String { "restore-proof-" + id.uuidString.lowercased() + ".txt" }

    enum Resolution { case verified, restart }

    @discardableResult
    func reconcile(window: LiveWindow?, verifyPrior: () throws -> Void, status: () throws -> String,
                   unchangedOriginalNeedsAttachment: () throws -> Bool,
                   verifyCurrent: () throws -> Void) throws -> Resolution {
        guard window == target.window else { throw Failure("Cannot identify the original attachment window") }
        do { try verifyPrior() }
        catch {
            if try status() == "clean", try unchangedOriginalNeedsAttachment() { return .restart }
            try verifyCurrent()
        }
        return .verified
    }
}

func requireRestoreIdentity(_ identity: LiveWindow?, expected: LiveWindow? = nil) throws -> LiveWindow {
    guard let identity, expected == nil || expected == identity else {
        throw Failure("Cannot establish a reusable identity for the restored window")
    }
    return identity
}

private func digest(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

func persist(_ data: Data, to file: URL) throws {
    let directory = file.deletingLastPathComponent()
    let temporary = directory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try data.write(to: temporary, options: .withoutOverwriting)
    try publishFile(temporary, to: file)
}

private func publishFile(_ temporary: URL, to file: URL) throws {
    let directory = file.deletingLastPathComponent()
    let writer = try FileHandle(forWritingTo: temporary)
    try writer.synchronize()
    guard fcntl(writer.fileDescriptor, F_FULLFSYNC) == 0 else {
        try writer.close()
        throw Failure("Cannot flush recovery progress")
    }
    try writer.close()
    guard rename(temporary.path, file.path) == 0 else { throw Failure("Could not publish restore progress") }
    let fd = open(directory.path, O_RDONLY)
    guard fd >= 0 else { throw Failure("Cannot sync restore directory") }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw Failure("Cannot sync restore directory") }
}

private func resource(_ name: String, _ ext: String) throws -> URL {
    guard let url = Bundle.module.url(forResource: name, withExtension: ext) else {
        throw Failure("Missing Word resource \(name).\(ext)")
    }
    return url
}

private func call(_ bin: String, _ args: [String]) throws -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: bin)
    process.arguments = args
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else { throw Failure(output) }
    return output
}

private func word(_ args: [String]) throws -> String {
    try call("/usr/bin/osascript", [resource("word_resume", "applescript").path] + args)
}

private func inspect(_ url: URL) throws -> String {
    guard Office.word.running != nil else { return "closed" }
    return try word(["inspect", url.path])
}

private func openWordFile(_ url: URL) async throws {
    guard try inspect(url) == "closed" else { return }
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Office.word.rawValue) else {
        throw Failure("Word is unavailable")
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config)
    for _ in 0..<40 {
        if try inspect(url) != "closed" { return }
        try await Task.sleep(nanoseconds: 150_000_000)
    }
    throw Failure("Word did not open \(url.lastPathComponent)")
}

private func liveIdentity(_ url: URL) throws -> LiveWindow? {
    guard let process = Office.word.running, let launch = process.launchDate else { return nil }
    let target = url.resolvingSymlinksInPath()
    let views = try windows(process).filter { documentURL($0)?.resolvingSymlinksInPath() == target }
    guard views.count == 1, let view = views.first else { return nil }
    return windowNumber(view, process: process, launch: launch)
}

// Word can report an open document several seconds before Accessibility and
// WindowServer agree on its frame. Never substitute a different live window.
private func waitForIdentity(_ url: URL, expected: LiveWindow? = nil) async throws -> LiveWindow {
    for _ in 0..<30 {
        if let identity = try liveIdentity(url) {
            return try requireRestoreIdentity(identity, expected: expected)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
    }
    throw Failure("Cannot identify the restored Word window for " + url.lastPathComponent)
}

func windowNumber(_ view: AXUIElement, process: NSRunningApplication, launch: Date) -> LiveWindow? {
    guard let position: CGPoint = geometry(view, kAXPositionAttribute, .cgPoint, .zero),
          let size: CGSize = geometry(view, kAXSizeAttribute, .cgSize, .zero) else { return nil }
    let title = attribute(view, kAXTitleAttribute) as? String
    let candidates = (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).filter {
        guard $0[kCGWindowOwnerPID as String] as? Int32 == process.processIdentifier,
              $0[kCGWindowLayer as String] as? Int == 0,
              let values = $0[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: values),
              rect.equalTo(CGRect(origin: position, size: size)) else { return false }
        if let observed = $0[kCGWindowName as String] as? String, let title, !observed.isEmpty {
            return title == observed
        }
        return true
    }
    guard candidates.count == 1, let number = candidates[0][kCGWindowNumber as String] as? Int else { return nil }
    return LiveWindow(launch: launch.timeIntervalSince1970, number: number)
}

private func secureLocalOriginal(_ url: URL) throws {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .volumeIsLocalKey, .isUbiquitousItemKey])
    let canonical = url.resolvingSymlinksInPath().path
    let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
    guard values.isRegularFile == true, values.volumeIsLocal == true, values.isUbiquitousItem != true,
          !canonical.hasPrefix(home + "/Library/CloudStorage/"),
          !canonical.hasPrefix(home + "/Library/Mobile Documents/") else {
        throw Failure("Only local, non-cloud originals support attached edits")
    }
}

private func editCopy(of package: URL, at copy: URL) throws {
    let manager = FileManager.default
    guard !manager.fileExists(atPath: copy.path) else { return }
    let stage = copy.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? manager.removeItem(at: stage) }
    try manager.copyItem(at: package, to: stage)
    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.path)
    try manager.moveItem(at: stage, to: copy)
}

private func transferSource(package: URL, work: URL, ordinal: Int) -> URL {
    work.appendingPathComponent("Source-\(package.deletingLastPathComponent().lastPathComponent)-\(ordinal).docx")
}

private func closeTransferSource(_ source: URL, hash: String) throws {
    guard FileManager.default.fileExists(atPath: source.path) else { return }
    guard try digest(source) == hash else { throw Failure("The recovery source has changed and was preserved") }
    let status = try inspect(source)
    if status != "closed" {
        guard status == "clean", try word(["close-source", source.path]) == "closed" else {
            throw Failure("The recovery source has live edits and was preserved")
        }
    }
    try FileManager.default.removeItem(at: source)
}

private func requestWordProof(original: URL, source: String, attempt: AttachmentAttempt, root: URL) throws {
    // LaunchServices grants Word access to this one scratch file. Keep it
    // separate from the durable proof until the live export has succeeded.
    let scratch = try officeTemporaryDirectory().appendingPathComponent("Verify-" + UUID().uuidString + ".docx")
    try editCopy(of: original, at: scratch)
    let seedHash = try digest(scratch)
    defer {
        // A failure before export can leave the unmodified seed open. Preserve
        // any file or window whose contents subsequently changed.
        if FileManager.default.fileExists(atPath: scratch.path) {
            try? closeTransferSource(scratch, hash: seedHash)
        }
    }
    _ = try call("/usr/bin/open", ["-g", "-b", Office.word.rawValue, scratch.path])
    for _ in 0..<40 {
        if try inspect(scratch) != "closed" { break }
        Thread.sleep(forTimeInterval: 0.15)
    }
    guard try inspect(scratch) == "clean", try word(["close-source", scratch.path]) == "closed" else {
        throw Failure("Could not prepare the disposable verification file")
    }
    _ = try requireRestoreIdentity(liveIdentity(original), expected: attempt.target.window)
    let operation = source == "verify" ? "verify" : "apply"
    guard try word([operation, original.path, source, scratch.path]) == "ok",
          try inspect(scratch) == "closed" else { throw Failure("Word did not finish the live export") }
    _ = try requireRestoreIdentity(liveIdentity(original), expected: attempt.target.window)
    try publishFile(scratch, to: root.appendingPathComponent(attempt.proofName))
}

private func verifyWordProof(package: URL, proof: URL) throws {
    _ = try call("/usr/bin/python3", [resource("word_body", "py").path, "verify", package.path, proof.path])
}

private func resumeAttachmentAttempt(_ doc: CapturedDocument, package: URL, work: URL, root: URL) throws -> URL? {
    let manager = FileManager.default
    let journal = work.appendingPathComponent("attaching.json")
    guard manager.fileExists(atPath: journal.path) else { return nil }
    let attempt = try JSONDecoder().decode(AttachmentAttempt.self, from: Data(contentsOf: journal))
    let proof = root.appendingPathComponent(attempt.proofName)
    func retireAttempt() throws {
        try closeTransferSource(transferSource(package: package, work: work, ordinal: doc.ordinal), hash: doc.sha256)
        try manager.removeItem(at: journal)
        try? manager.removeItem(at: proof)
    }
    guard let current = try previouslyRestoredURL(attempt.target) else {
        if let original = doc.original, manager.fileExists(atPath: original),
           try inspect(URL(fileURLWithPath: original)) != "closed" {
            throw Failure("A different window now owns the interrupted attachment. Its edits were preserved")
        }
        // Its window is gone. Dispose of this abandoned attempt before a new
        // one evaluates the original's current fingerprint.
        try retireAttempt()
        return nil
    }
    let resolution = try attempt.reconcile(window: liveIdentity(current), verifyPrior: {
        try verifyWordProof(package: package, proof: proof)
    }, status: { try inspect(current) }, unchangedOriginalNeedsAttachment: {
        guard let path = doc.original, let fingerprint = doc.originalSHA256,
              current.resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath(),
              try digest(current) == fingerprint else { return false }
        return try call("/usr/bin/python3", [resource("word_body", "py").path, "eligible",
                                             current.path, package.path]) == "attach"
    }, verifyCurrent: {
        // A dirty window is only inspected; a mismatch leaves its edits intact.
        if manager.fileExists(atPath: proof.path) { try manager.removeItem(at: proof) }
        try requestWordProof(original: current, source: "verify", attempt: attempt, root: root)
        do { try verifyWordProof(package: package, proof: proof) }
        catch { throw Failure("Could not verify the interrupted attachment. The current Word edits were preserved") }
    })
    let confirmed = try requireRestoreIdentity(liveIdentity(current), expected: attempt.target.window)
    if resolution == .restart {
        // The original still contains the clean baseline. The normal attachment
        // path rechecks the hash, window and Word's Saved flag before mutation.
        try retireAttempt()
        return nil
    }
    try persist(JSONEncoder().encode(WindowReceipt(path: current.path, window: confirmed)),
                to: work.appendingPathComponent("attached.json"))
    try retireAttempt()
    return current
}

private func attachEdits(_ doc: CapturedDocument, _ original: URL, package: URL,
                         work: URL, root: URL) async throws {
    guard let oldFingerprint = doc.originalSHA256 else { throw Failure("Missing original fingerprint") }
    try secureLocalOriginal(original)
    let script = try resource("word_body", "py").path
    let strategy = try call("/usr/bin/python3", [script, "eligible", original.path, package.path])
    try await openWordFile(original)
    let window = try await waitForIdentity(original)

    let receipt = WindowReceipt(path: original.path, window: window)
    let receiptURL = work.appendingPathComponent("attached.json")
    if strategy == "clean" {
        guard try digest(original) == oldFingerprint else { throw Failure("Original changed while opening") }
        try persist(JSONEncoder().encode(receipt), to: receiptURL)
        return
    }
    let status = try inspect(original)
    if status == "dirty" {
        // Word may already have the exact captured edits, e.g. after relaunch
        // without a receipt. Verify in place; this path cannot overwrite live work.
        let attempt = AttachmentAttempt(id: UUID(), target: receipt)
        try persist(JSONEncoder().encode(attempt), to: work.appendingPathComponent("attaching.json"))
        guard try resumeAttachmentAttempt(doc, package: package, work: work, root: root) != nil else {
            throw Failure("The already-open Word window disappeared during verification")
        }
        return
    }
    guard status == "clean" else { throw Failure("Original is unavailable or read-only") }

    // A live Word document always opens from a disposable copy. Keep the immutable archive closed.
    let source = transferSource(package: package, work: work, ordinal: doc.ordinal)
    try editCopy(of: package, at: source)
    try await openWordFile(source)
    defer { try? closeTransferSource(source, hash: doc.sha256) }
    guard try digest(source) == doc.sha256, try digest(original) == oldFingerprint else {
        throw Failure("Original or recovery source changed before attachment")
    }
    let attempt = AttachmentAttempt(id: UUID(), target: receipt)
    let journal = work.appendingPathComponent("attaching.json")
    let proof = root.appendingPathComponent(attempt.proofName)
    try persist(JSONEncoder().encode(attempt), to: journal)
    try requestWordProof(original: original, source: source.path, attempt: attempt, root: root)
    try verifyWordProof(package: package, proof: proof)
    guard try digest(original) == oldFingerprint, try inspect(original) == "dirty" else {
        throw Failure("The original's bytes or Word editing state changed unexpectedly")
    }
    _ = try await waitForIdentity(original, expected: receipt.window)
    try persist(JSONEncoder().encode(receipt), to: receiptURL)
    try closeTransferSource(source, hash: doc.sha256)
    try FileManager.default.removeItem(at: journal)
    try? FileManager.default.removeItem(at: proof)
}

// Persist the intent before creating a pathless document. It has no URL to use
// for deduplication if the command is interrupted before Word returns its name.
private struct UntitledRestore: Codable {
    let launch: Double
    var window: LiveWindow?
    var name: String?
}

private func restoreUntitled(_ doc: CapturedDocument, package: URL, work: URL, legacyCopy: URL) async throws {
    let manager = FileManager.default
    let journal = work.appendingPathComponent("untitled.json")
    let source = transferSource(package: package, work: work, ordinal: doc.ordinal)
    // Older releases let users save directly to this working copy.
    let input = manager.fileExists(atPath: legacyCopy.path) ? legacyCopy : package
    let fingerprint = try digest(input)
    let placement = [doc.left, doc.top, doc.width, doc.height].map { String(Int($0.rounded())) } + [String(doc.state)]
    if manager.fileExists(atPath: journal.path) {
        let prior = try JSONDecoder().decode(UntitledRestore.self, from: Data(contentsOf: journal))
        if let app = Office.word.running, let launch = app.launchDate,
           prior.launch == launch.timeIntervalSince1970 {
            guard let expected = prior.window, let name = prior.name else {
                throw Failure("Word may have created an untitled document during an interrupted restore. Its windows were preserved.")
            }
            for view in try windows(app) {
                guard let actual = windowNumber(view, process: app, launch: launch) else {
                    throw Failure("Cannot identify an existing Word window while resuming untitled work")
                }
                if actual == expected {
                    // A first Save As can give this same window a user-chosen path.
                    try closeTransferSource(source, hash: fingerprint)
                    if documentURL(view) == nil {
                        guard try word(["place-untitled", name] + placement) == "ok" else {
                            throw Failure("Cannot place the existing untitled window")
                        }
                    }
                    return
                }
            }
        }
    } else if let existing = try previouslyRestoredURL(receipt: work.appendingPathComponent("restored.json")) {
        if existing.resolvingSymlinksInPath() != legacyCopy.resolvingSymlinksInPath() { return }
        throw Failure("An older recovered file is still open. Close it after preserving any edits to resume it as untitled.")
    }
    if Office.word.running != nil, try word(["has-untitled", doc.name]) == "yes" {
        throw Failure("A matching untitled Word window is already open and its identity is uncertain")
    }
    if input == legacyCopy, try inspect(input) != "closed" {
        throw Failure("The previous recovery file is open and may contain newer edits")
    }
    try editCopy(of: input, at: source)
    defer { try? closeTransferSource(source, hash: fingerprint) }
    guard try digest(source) == fingerprint else { throw Failure("Transfer source differs from the recovery package") }
    try await openWordFile(source)
    guard let app = Office.word.running, let launch = app.launchDate else { throw Failure("Cannot identify Word") }
    var receipt = UntitledRestore(launch: launch.timeIntervalSince1970)
    try persist(JSONEncoder().encode(receipt), to: journal)
    let result = try word(["new-from-capture", source.path]).components(separatedBy: "\n")
    guard result.count == 2, !result[0].isEmpty, !result[1].isEmpty else {
        throw Failure("Cannot identify the new untitled Word document")
    }
    for _ in 0..<30 {
        let matches = try windows(app).filter { (attribute($0, kAXTitleAttribute) as? String) == result[1] && documentURL($0) == nil }
        if matches.count == 1, let identity = windowNumber(matches[0], process: app, launch: launch) {
            receipt.window = identity
            receipt.name = result[0]
            try persist(JSONEncoder().encode(receipt), to: journal)
            try closeTransferSource(source, hash: fingerprint)
            guard try word(["place-untitled", result[0]] + placement) == "ok" else { throw Failure("Cannot place untitled window") }
            print("\(doc.name) → \(result[0]) (untitled)")
            return
        }
        try await Task.sleep(nanoseconds: 150_000_000)
    }
    throw Failure("Cannot identify the newly created untitled Word window")
}

private func restoreDocument(_ doc: CapturedDocument, generation: URL, work: URL, root: URL) async throws {
    let manager = FileManager.default
    try manager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let package = generation.appendingPathComponent(doc.filename)
    guard try digest(package) == doc.sha256 else { throw Failure("Damaged recovery package") }
    let name = (doc.name as NSString).deletingPathExtension
    let copy = work.appendingPathComponent("Recovered \(name.prefix(70)) (\(doc.ordinal)).docx")
    if doc.original == nil {
        try await restoreUntitled(doc, package: package, work: work, legacyCopy: copy)
        return
    }
    let receipt = work.appendingPathComponent("attached.json")
    let restoredReceipt = work.appendingPathComponent("restored.json")
    let target: URL
    if let recovered = try previouslyRestoredURL(receipt: restoredReceipt) {
        // A native Save As can change the URL of an already-restored window.
        target = recovered
    } else if let recovered = try resumeAttachmentAttempt(doc, package: package, work: work, root: root) {
        target = recovered
    } else if manager.fileExists(atPath: copy.path) {
        // Its deterministic path belongs to this generation/item. Further native saves take precedence.
        target = copy
        try await openWordFile(copy)
    } else if let path = doc.original, manager.fileExists(atPath: path) {
        let original = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let existing = manager.fileExists(atPath: receipt.path)
            ? try JSONDecoder().decode(WindowReceipt.self, from: Data(contentsOf: receipt)) : nil
        if let existing, existing.path == original.path,
           try liveIdentity(original) == existing.window {
            target = original
        } else if try digest(original) == doc.originalSHA256 {
            try await attachEdits(doc, original, package: package, work: work, root: root)
            target = original
        } else {
            target = copy
            try editCopy(of: package, at: copy)
            try await openWordFile(copy)
        }
    } else {
        if let path = doc.original, try liveIdentity(URL(fileURLWithPath: path)) != nil {
            throw Failure("An open original moved or disappeared; its live edits remain open")
        }
        target = copy
        try editCopy(of: package, at: copy)
        try await openWordFile(copy)
    }
    guard try inspect(target) != "read-only" else { throw Failure("Word opened the recovered file read-only") }
    let identity = try await waitForIdentity(target)
    try persist(JSONEncoder().encode(WindowReceipt(path: target.path, window: identity)), to: restoredReceipt)
    let placement = [doc.left, doc.top, doc.width, doc.height].map { String(Int($0.rounded())) }
    guard try word(["place", target.path] + placement + [String(doc.state)]) == "ok" else {
        throw Failure("Recovered window unavailable for placement")
    }
    _ = try await waitForIdentity(target, expected: identity)
    print("\(doc.name) → \(target.path)")
}

private func previouslyRestoredURL(receipt file: URL) throws -> URL? {
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    return try previouslyRestoredURL(JSONDecoder().decode(WindowReceipt.self, from: Data(contentsOf: file)))
}

private func previouslyRestoredURL(_ receipt: WindowReceipt) throws -> URL? {
    guard let process = Office.word.running else { return nil }
    guard let launch = process.launchDate else { throw Failure("Cannot identify the running Word process") }
    guard launch.timeIntervalSince1970 == receipt.window.launch else { return nil }
    var uncertain = false
    for view in try windows(process) {
        guard let number = windowNumber(view, process: process, launch: launch) else {
            if documentURL(view) != nil { uncertain = true }
            continue
        }
        if number == receipt.window {
            guard let url = documentURL(view), FileManager.default.fileExists(atPath: url.path) else {
                throw Failure("An already-restored window no longer has an accessible local path")
            }
            return url
        }
    }
    if uncertain { throw Failure("Could not reconcile a Word window with the previous recovery") }
    return nil
}

func resumeWordSession(root: URL) async throws {
    let stateFile = root.appendingPathComponent("state.json")
    guard FileManager.default.fileExists(atPath: stateFile.path) else { throw Failure("No complete Word session to resume") }
    guard AXIsProcessTrusted() else { throw Failure("Accessibility permission is required for Word recovery") }
    guard var state = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any],
          state["pending"] is Bool, let id = state["generation"] as? String, UUID(uuidString: id) != nil else {
        throw Failure("Invalid complete-session pointer")
    }
    let generation = root.appendingPathComponent("generations/\(id)")
    let manifest = try JSONDecoder().decode(CaptureManifest.self, from: Data(contentsOf: generation.appendingPathComponent("manifest.json")))
    let docs = manifest.documents
    guard manifest.version == 1, manifest.generation == id, !docs.isEmpty,
          docs.map(\.ordinal).sorted() == Array(1...docs.count),
          Set(docs.compactMap(\.original)).count == docs.compactMap(\.original).count,
          docs.allSatisfy({ doc in
              doc.filename == "\(doc.ordinal).docx" && !doc.name.isEmpty &&
              !doc.name.contains("/") && !doc.name.contains("\n") &&
              (doc.original == nil || (doc.original!.hasPrefix("/") && !doc.original!.contains("\n"))) &&
              (0...2).contains(doc.state) && doc.width > 0 && doc.height > 0 &&
              [doc.left, doc.top, doc.width, doc.height].allSatisfy { $0.isFinite && abs($0) < 100_000 }
          }) else { throw Failure("Ambiguous or invalid Word session manifest") }
    var failed: [String] = []
    for doc in docs {
        do {
            let work = root.appendingPathComponent("restores/\(id)/\(doc.ordinal)")
            try await restoreDocument(doc, generation: generation, work: work, root: root)
        } catch {
            failed.append("\(doc.name): \(error.localizedDescription)")
        }
    }
    guard failed.isEmpty else { throw Failure(failed.joined(separator: "\n")) }
    // LaunchServices can momentarily return an incomplete record immediately after
    // a native open/activation. Never release monitor suppression without a launch identity.
    var launch = Office.word.running?.launchDate
    for _ in 0..<10 where launch == nil {
        try await Task.sleep(nanoseconds: 100_000_000)
        launch = Office.word.running?.launchDate
    }
    guard let launch else { throw Failure("Could not confirm the running Word process after recovery") }
    state["resumedLaunch"] = launch.timeIntervalSince1970
    state["pending"] = false
    try persist(JSONSerialization.data(withJSONObject: state), to: stateFile)
}
