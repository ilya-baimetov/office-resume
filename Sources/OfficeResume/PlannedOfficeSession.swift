import AppKit

let plannedSessionRoot = officeSupportDirectory.appendingPathComponent("Sessions", isDirectory: true)

struct PlannedHost: Codable {
    let generation: UUID
    let launch: Date
    let pid: Int32
    var windows: [Window]
    var resumedLaunch: Date?
    var skippedItems: Int?
    var quitIncomplete: Bool?
    var recoverWhenOpened: Bool?
    var capturedAt: Date?
    var automaticAttemptedLaunch: Date?
    var displayTopology: EditorDisplayTopology?
    var carriedEditorGenerations: Set<UUID>?

    func positioned(using history: History?, on topology: EditorDisplayTopology?) -> Self {
        guard let displayTopology, let topology, displayTopology != topology,
              let layouts = history?.displayLayouts else { return self }
        var updated = self
        updated.windows = layouts.preferredWindows(windows, on: topology)
        return updated
    }

    func canMonitorOpenHost(_ process: NSRunningApplication?) -> Bool {
        quitIncomplete == true && process != nil
    }

    func matches(_ process: NSRunningApplication?) -> Bool {
        guard let process, let date = process.launchDate else { return false }
        return pid == process.processIdentifier && abs(launch.timeIntervalSince(date)) < 0.001
    }

    func directory(_ app: Office, in root: URL) -> URL {
        root.appendingPathComponent(generation.uuidString, isDirectory: true)
            .appendingPathComponent(app.rawValue, isDirectory: true)
    }

    // A partial Quit may already have closed some documents. Keep those views
    // and refresh the layout of named originals that are still open on retry.
    mutating func refreshEditorViews(_ live: [Window], captureDirectory: URL) {
        let current = live.filter { window in
            guard let file = window.file?.standardizedFileURL else { return false }
            return file.deletingLastPathComponent().path != captureDirectory.standardizedFileURL.path
        }
        let paths = Set(current.compactMap { $0.file?.standardizedFileURL })
        windows.removeAll { $0.file.map { paths.contains($0.standardizedFileURL) } == true }
        windows.append(contentsOf: current)
    }
}

func shouldRecoverPreparedHost(_ host: PlannedHost, launch: Date, openedForSetup: Bool) -> Bool {
    host.recoverWhenOpened == true && host.resumedLaunch == nil && host.quitIncomplete != true
        && !openedForSetup && launch != host.launch && launch != host.automaticAttemptedLaunch
}

struct PlannedSession: Codable {
    let version: Int
    var hosts: [String: PlannedHost]
    var outstandingOutlook: [PlannedHost]?

    static func read(_ root: URL) throws -> Self? {
        let file = root.appendingPathComponent("current.json")
        do {
            let saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            guard saved.version == 1, !saved.hosts.isEmpty,
                  saved.hosts.keys.allSatisfy({ Office(rawValue: $0) != nil }) else {
                throw Failure("Unrecognized Office session. The checkpoint has been retained.")
            }
            return saved
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func write(_ root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try persist(encoder.encode(self), to: root.appendingPathComponent("current.json"))
    }

    // Publish only after the on-disk replacement succeeded. Another host can
    // finish even if this write fails, without inheriting an uncommitted receipt.
    mutating func publish(_ candidate: PlannedSession, to root: URL) throws {
        try candidate.write(root)
        self = candidate
    }

    // A second Quit should retain an unopened host from a partially restored session.
    func pendingHosts() -> [String: PlannedHost] {
        hosts.filter { $0.value.resumedLaunch == nil }
    }
}

private struct OfficeSessionBusy: LocalizedError {
    var errorDescription: String? { "Another Office session command is in progress." }
}

private func checkpointLock(_ root: URL) throws -> WordCommandLock {
    _ = try profileDestination(root.path)
    guard let lock = try WordCommandLock(root) else { throw OfficeSessionBusy() }
    return lock
}

func preparingFile(_ app: Office, in root: URL) -> URL {
    root.appendingPathComponent(app.rawValue + "-preparing.json")
}

private func preparedInventory(_ host: PlannedHost, app: Office, in root: URL) -> URL {
    host.directory(app, in: root).appendingPathComponent(app == .outlook ? "outlook.json" : "editor.json")
}

func hasPlannedSession(in root: URL = plannedSessionRoot) -> Bool {
    if FileManager.default.fileExists(atPath: root.appendingPathComponent("current.json").path) { return true }
    return Office.allCases.contains { app in (try? interruptedHost(app, in: root)) != nil }
}

func hasMonitoredSession(in directory: URL) -> Bool {
    Office.allCases.contains { savedMonitoredHistory($0, in: directory)?.hasRecovery == true }
}

enum SessionRecoverySource: Equatable { case planned, monitored }

private func checkpointDate(_ host: PlannedHost, app: Office, root: URL) -> Date? {
    host.capturedAt ?? (try? preparedInventory(host, app: app, in: root)
        .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
}

func monitorIsNewerThanPlan(_ monitored: History?, _ planned: PlannedHost, app: Office, root: URL) -> Bool {
    guard let observed = monitored?.capturedAt, let prepared = checkpointDate(planned, app: app, root: root)
    else { return false }
    return observed > prepared
}

func latestRecoverySource(planned: PlannedHost?, monitored: History?,
                          legacyPlannedDate: Date? = nil) -> SessionRecoverySource? {
    guard let planned else { return monitored?.hasRecovery == true ? .monitored : nil }
    if let monitored, let capture = monitored.capturedAt,
       let plannedCapture = planned.capturedAt ?? legacyPlannedDate, capture > plannedCapture {
        if monitored.hasRecovery { return .monitored }
        // An intentionally empty recent workspace supersedes a consumed plan.
        return planned.resumedLaunch == nil ? .planned : nil
    }
    // Old monitor files have no capture date and can be rewritten at exit
    // or during replay. Keep an unconsumed plan when the ordering is unclear.
    if planned.resumedLaunch != nil, monitored?.hasRecovery == true,
       monitored?.capturedAt == nil || (planned.capturedAt ?? legacyPlannedDate) == nil {
        return .monitored
    }
    return .planned
}

func interruptedHost(_ app: Office, in root: URL) throws -> PlannedHost? {
    let file = preparingFile(app, in: root)
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    let host = try JSONDecoder().decode(PlannedHost.self, from: Data(contentsOf: file))
    return FileManager.default.fileExists(atPath: preparedInventory(host, app: app, in: root).path) ? host : nil
}

private func interruptedHosts(in root: URL) throws -> [String: PlannedHost] {
    var hosts: [String: PlannedHost] = [:]
    for app in Office.allCases { hosts[app.rawValue] = try interruptedHost(app, in: root) }
    return hosts
}

// Launch Services can briefly omit a live host as its windows register or close.
// Retain the identified process and launch date through the operation.
private func runningHost(_ app: Office) throws -> (NSRunningApplication, Date) {
    guard let process = app.running, !process.isTerminated, let launch = process.launchDate else {
        throw Failure("Cannot identify the running " + app.displayName + " instance.")
    }
    return (process, launch)
}

/// Uniform host lifecycle adapter across all 4 Office apps so prepare, close,
/// and resume share one orchestrator path.
private struct OfficeHostAdapter {
    let prepareNew: (_ folder: URL, _ stagedURL: URL, _ entry: PlannedHost, _ history: History?) async throws -> HostOperation<PlannedHost>
    let prepareExisting: (_ folder: URL) async throws -> Void
    let closeBeforeQuit: (_ folder: URL, _ process: NSRunningApplication) async throws -> (() throws -> Void)?
    let restore: (_ process: NSRunningApplication, _ folder: URL, _ entry: PlannedHost,
                  _ launchingWithoutWindows: Bool, _ waitsForOlderDrafts: Bool,
                  _ metrics: RecoveryMetrics?) async throws -> HostOperation<Int>

    func resume(_ process: NSRunningApplication, _ launch: Date, _ folder: URL,
                _ entry: PlannedHost, _ launchingWithoutWindows: Bool,
                _ waitsForOlderDrafts: Bool, _ metrics: RecoveryMetrics?) async throws -> HostOperation<HostRestoreReceipt> {
        try await restore(process, folder, entry, launchingWithoutWindows, waitsForOlderDrafts, metrics).map { skipped in
            guard !process.isTerminated else { throw Failure("The application closed during recovery.") }
            return HostRestoreReceipt(launch: launch, skipped: skipped)
        }
    }

    static func forApp(_ app: Office) -> OfficeHostAdapter {
        switch app {
        case .outlook:
            return OfficeHostAdapter(
                prepareNew: { folder, stagedURL, entry, history in
                    func discardEmptyStage() throws {
                        if rmdir(folder.path) == 0 {
                            try FileManager.default.removeItem(at: stagedURL)
                            _ = rmdir(folder.deletingLastPathComponent().path)
                        }
                    }
                    do {
                        let finish = try beginOutlookCapture(at: folder.appendingPathComponent("outlook.json"),
                                                             monitoredCheckpoint: history?.outlook)
                        return .foreground {
                            do { try finish() }
                            catch {
                                try discardEmptyStage()
                                throw error
                            }
                            return entry
                        }
                    } catch {
                        try discardEmptyStage()
                        throw error
                    }
                },
                prepareExisting: { _ in },
                closeBeforeQuit: { folder, _ in
                    try validateOutlookBeforeQuit(at: folder.appendingPathComponent("outlook.json"))
                },
                restore: { _, folder, _, _, waitsForOlderDrafts, metrics in
                    let file = folder.appendingPathComponent("outlook.json")
                    if waitsForOlderDrafts {
                        // Older drafts and the current session share Outlook's selection.
                        return .foreground { try await beginOutlookRestore(from: file, metrics: metrics).finish() }
                    }
                    return try await beginOutlookRestore(from: file, metrics: metrics)
                }
            )
        case .word, .excel, .powerpoint:
            return OfficeHostAdapter(
                prepareNew: { folder, _, entry, history in
                    var prepared = entry
                    if let windows = try await prepareEditorSession(app, in: folder, checkpoint: history?.windows,
                                                                    liveWindows: entry.windows) {
                        prepared.windows = windows
                    }
                    return .finished(prepared)
                },
                prepareExisting: { folder in
                    try await prepareEditorSession(app, in: folder)
                },
                closeBeforeQuit: { folder, process in
                    try await closeEditorDocuments(app, in: folder, process: process)
                    return nil
                },
                restore: { process, folder, entry, launchingWithoutWindows, _, metrics in
                    try await beginEditorSessionRestore(app, from: folder, process: process, savedWindows: entry.windows,
                                                        capturedWithoutWindows: launchingWithoutWindows, metrics: metrics)
                }
            )
        }
    }
}

private func quitCapturedHost(_ app: Office, entry: PlannedHost?, root: URL,
                              process: NSRunningApplication) async throws -> [String] {
    if let entry, !entry.matches(process) {
        throw Failure("The application was restarted during capture. Its new windows were left open.")
    }
    if process.isTerminated { return [] }
    let exit = DispatchSource.makeProcessSource(identifier: process.processIdentifier, eventMask: .exit, queue: .global())
    let (events, completion) = AsyncStream<Bool>.makeStream()
    exit.setEventHandler { completion.yield(true) }
    exit.activate()
    defer { exit.cancel(); completion.finish() }
    var pendingExit = events.makeAsyncIterator()

    func hasExited() -> Bool {
        process.isTerminated || (kill(process.processIdentifier, 0) != 0 && errno == ESRCH)
    }

    return try await finishPlannedQuit(prepareForExit: {
        if let entry, !process.isTerminated {
            let verify = try await OfficeHostAdapter.forApp(app).closeBeforeQuit(entry.directory(app, in: root), process)
            try verify?()
        }
    }, requestExit: { force in
        if process.isTerminated { return true }
        guard force ? process.forceTerminate() : process.terminate() else { return hasExited() }
        let timeout = DispatchWorkItem { completion.yield(false) }
        DispatchQueue.global().asyncAfter(deadline: .now() + (force ? 3 : 10), execute: timeout)
        defer { timeout.cancel() }
        return await pendingExit.next() == true || hasExited()
    })
}

func finishPlannedQuit(prepareForExit: () async throws -> Void,
                       requestExit: (_ forced: Bool) async -> Bool) async throws -> [String] {
    var warnings: [String] = []
    do { try await prepareForExit() }
    catch is CancellationError { throw CancellationError() }
    catch { warnings.append(error.localizedDescription) }
    try Task.checkCancellation()
    if await requestExit(false) { return warnings }
    try Task.checkCancellation()
    let exited = await requestExit(true)
    try Task.checkCancellation()
    guard exited else { throw Failure("The application is still open after a force-quit request.") }
    warnings.append("The application did not quit normally and was force quit. Recent edits may be missing.")
    return warnings
}

enum HostOperation<T> {
    case finished(T)
    case foreground(() async throws -> T)

    func map<U>(_ transform: @escaping (T) throws -> U) throws -> HostOperation<U> {
        switch self {
        case .finished(let value): return .finished(try transform(value))
        case .foreground(let finish): return .foreground { try await transform(finish()) }
        }
    }

    func finish() async throws -> T {
        switch self {
        case .finished(let value): return value
        case .foreground(let finish): return try await finish()
        }
    }
}

struct HostRestoreReceipt {
    let launch: Date
    let skipped: Int
    var incomplete: RecoveryItemsSkipped? { skipped > 0 ? RecoveryItemsSkipped(count: skipped) : nil }

    func record(in entry: inout PlannedHost) {
        entry.resumedLaunch = launch
        entry.skippedItems = incomplete?.count
        entry.quitIncomplete = nil
    }
}

/// Workers own different host journals. Only the completion consumer changes the shared ledger.
func runHostOperations<T>(_ apps: [Office], perform: @escaping (Office) async throws -> HostOperation<T>,
                          beforeForeground: () async -> Void = {},
                          completed: (Office, Result<T, Error>) async throws -> Void) async throws {
    var foreground: [Office: () async throws -> T] = [:]
    try await withThrowingTaskGroup(of: (Office, Result<HostOperation<T>, Error>).self) { group in
        for app in apps {
            group.addTask {
                do { return (app, .success(try await perform(app))) }
                catch { return (app, .failure(error)) }
            }
        }
        for try await (app, result) in group {
            switch result {
            case .success(.finished(let value)): try await completed(app, .success(value))
            case .success(.foreground(let finish)): foreground[app] = finish
            case .failure(let error): try await completed(app, .failure(error))
            }
        }
    }
    // Opening and closing Office windows can change focus. Finish background
    // work before executing a shortcut or a command from the foreground menu.
    await beforeForeground()
    for app in apps {
        guard let finish = foreground[app] else { continue }
        let result: Result<T, Error>
        do { result = .success(try await finish()) }
        catch { result = .failure(error) }
        try await completed(app, result)
    }
}

private func prepareHost(_ app: Office, process: NSRunningApplication, previous: PlannedHost?,
                         generation: UUID, root: URL, monitorDirectory: URL) async throws -> HostOperation<PlannedHost> {
    try await AutomationSetup().requireForCommand(app, capturedPID: process.processIdentifier)
    let adapter = OfficeHostAdapter.forApp(app)
    // Preserve the only copy of pending work, even after a manual relaunch.
    let stagedURL = preparingFile(app, in: root)
    if app != .outlook, var old = previous, old.matches(process) {
        old.quitIncomplete = nil
        old.refreshEditorViews(try windows(process).map(recordEditorWindow), captureDirectory: old.directory(app, in: root))
        try await adapter.prepareExisting(old.directory(app, in: root))
        return .finished(old)
    } else {
        guard let launch = process.launchDate else { throw Failure("Cannot identify the running application.") }
        // Save As can rebind an untitled document before later items finish.
        // Persist its staging location first so a retry uses the same inventory.
        let staged: PlannedHost?
        if FileManager.default.fileExists(atPath: stagedURL.path) {
            staged = try JSONDecoder().decode(PlannedHost.self, from: Data(contentsOf: stagedURL))
        } else { staged = nil }
        var entry: PlannedHost
        if var staged, staged.matches(process) {
            staged.quitIncomplete = nil
            if app != .outlook {
                staged.refreshEditorViews(try windows(process).map(recordEditorWindow), captureDirectory: staged.directory(app, in: root))
                try persist(JSONEncoder().encode(staged), to: stagedURL)
            }
            entry = staged
        } else {
            let interrupted = staged.flatMap {
                FileManager.default.fileExists(atPath: preparedInventory($0, app: app, in: root).path) ? $0 : nil
            }
            if app == .outlook, let interrupted, interrupted.quitIncomplete != true {
                throw Failure("Resume the interrupted session first.")
            }
            let live = try windows(process).map(recordEditorWindow)
            entry = PlannedHost(generation: generation, launch: launch, pid: process.processIdentifier,
                                windows: live, resumedLaunch: nil, recoverWhenOpened: true)
            let folder = try profileDestination(entry.directory(app, in: root).path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if app != .outlook, previous != nil || interrupted != nil {
                try carryEditorCheckpoint(app, from: previous, staged: interrupted, into: entry, root: root)
                var capturedFiles = Set(live.compactMap { $0.file.map(namedLayoutURL) })
                var generations: Set<UUID> = []
                for prior in [interrupted, previous].compactMap({ $0 }) {
                    generations.insert(prior.generation)
                    generations.formUnion(prior.carriedEditorGenerations ?? [])
                    let missing = prior.windows.filter { window in
                        window.file.map { !capturedFiles.contains(namedLayoutURL($0)) } == true
                    }
                    entry.windows.append(contentsOf: missing)
                    capturedFiles.formUnion(missing.compactMap { $0.file.map(namedLayoutURL) })
                }
                entry.carriedEditorGenerations = generations
            }
            try persist(JSONEncoder().encode(entry), to: stagedURL)
        }
        let folder = try profileDestination(entry.directory(app, in: root).path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let history = currentMonitoredHistory(for: app, launch: launch, in: monitorDirectory)
        return try await adapter.prepareNew(folder, stagedURL, entry, history)
    }
}

func beginPreparedHostRecovery(_ app: Office, entry: PlannedHost, process: NSRunningApplication,
                               root: URL, metrics: RecoveryMetrics? = nil) async throws -> HostOperation<HostRestoreReceipt> {
    guard let launch = process.launchDate else { throw Failure("The application launch is unidentified.") }
    let folder = entry.directory(app, in: root)
    _ = try profileDestination(folder.path)
    if app == .outlook {
        try await AutomationSetup().requireForCommand(app, capturedPID: process.processIdentifier)
    } else {
        _ = try await AutomationSetup().prepareRunningHost(app, capturedPID: process.processIdentifier)
    }
    // Older Outlook generations belong to separate sessions. The explicit
    // Resume operation reconciles those in their original order.
    return try await OfficeHostAdapter.forApp(app).resume(process, launch, folder, entry, false, false, metrics)
}

struct OfficeRecoveryNotice: LocalizedError {
    enum Kind { case unverifiedQuit, incompleteQuit, incompleteRestore, layoutOnly }

    let kind: Kind
    let details: String
    var layoutDetails: String? = nil

    var errorDescription: String? { [details, layoutDetails].compactMap { $0 }.joined(separator: "\n") }
    var outcome: SupportOutcome { kind == .unverifiedQuit ? .succeeded : .failed }

    var presentation: (title: String, details: String)? {
        let title: String
        switch kind {
        case .unverifiedQuit: title = "Office closed. Check your recent work"
        case .incompleteQuit: title = "Quit Office was incomplete"
        case .incompleteRestore: title = "Some Office windows could not be restored"
        case .layoutOnly: return nil
        }
        return (title, details)
    }
}

struct OfficeQuitReport {
    var warnings: [String] = []
    var failures: [String] = []
}

func quitPlannedOffice(root: URL = plannedSessionRoot, apps: [Office] = Office.allCases, supportLog: SupportLog? = nil,
                       monitorDirectory: URL = officeSupportDirectory.appendingPathComponent("Monitor")) async throws -> String {
    let candidates = apps.compactMap { app in app.running.map { (app, $0) } }
    guard !candidates.isEmpty else { return "Office is already closed" }

    var preparationWarnings: [String] = []
    let lock: WordCommandLock?
    do { lock = try checkpointLock(root) }
    catch let busy as OfficeSessionBusy { throw busy }
    catch {
        lock = nil
        preparationWarnings.append("The recovery checkpoint location could not be accessed.")
        await supportLog?.record(.quitOffice, .checkpoint, .failed, error: error)
    }
    defer { withExtendedLifetime(lock) {} }
    var legacyWordLock: WordCommandLock?
    var preserveLegacyWord = false
    if lock != nil, root == plannedSessionRoot && candidates.contains(where: { $0.0 == .word }) &&
       FileManager.default.fileExists(atPath: wordSessionRoot.appendingPathComponent("state.json").path) {
        do {
            guard let wordLock = try WordCommandLock(wordSessionRoot) else { throw Failure("Word recovery is in progress.") }
            legacyWordLock = wordLock
            preserveLegacyWord = try wordMonitorState(wordSessionRoot)?.pending == true
        } catch {
            preserveLegacyWord = true
            preparationWarnings.append("Word: " + error.localizedDescription)
        }
    }
    defer { withExtendedLifetime(legacyWordLock) {} }
    let previous: PlannedSession?
    let canPublish: Bool
    do {
        previous = try lock == nil ? nil : PlannedSession.read(root)
        canPublish = lock != nil
    } catch {
        previous = nil
        canPublish = false
        preparationWarnings.append("The existing recovery checkpoint could not be read and was preserved.")
        await supportLog?.record(.quitOffice, .checkpoint, .failed, error: error)
    }
    let generation = UUID()
    var saved = PlannedSession(version: 1, hosts: previous?.pendingHosts() ?? [:])
    saved.outstandingOutlook = previous?.outstandingOutlook
    var prepared: Set<Office> = []
    let processes = Dictionary(uniqueKeysWithValues: candidates)
    let previousHosts = saved.hosts
    let captureTopology = await MainActor.run { EditorDisplayTopology.current() }
    let preparationStarted = ContinuousClock.now

    func keep(_ entry: PlannedHost, for app: Office) {
        if app == .outlook, let prior = previousHosts[app.rawValue], prior.generation != entry.generation {
            saved.outstandingOutlook = (saved.outstandingOutlook ?? []) + [prior]
        }
        saved.hosts[app.rawValue] = entry
    }

    let captureApps = lock == nil ? [] : candidates.map { $0.0 }
    try await runHostOperations(captureApps, perform: { app in
        guard let process = processes[app] else { throw Failure("The application closed before preparation.") }
        if app == .word && preserveLegacyWord { throw Failure("The pending Word recovery checkpoint was preserved.") }
        return try await prepareHost(app, process: process, previous: previousHosts[app.rawValue],
                                     generation: generation, root: root, monitorDirectory: monitorDirectory)
    }) { app, outcome in
        switch outcome {
        case .success(var entry):
            entry.capturedAt = Date()
            if app != .outlook { entry.displayTopology = captureTopology }
            keep(entry, for: app)
            prepared.insert(app)
            await supportLog?.record(.quitOffice, .prepare, .succeeded, app: app, started: preparationStarted)
        case .failure(let error):
            if error is CancellationError { throw error }
            if var entry = (try? interruptedHost(app, in: root)) ?? previousHosts[app.rawValue],
               entry.matches(processes[app]) {
                entry.quitIncomplete = nil
                entry.recoverWhenOpened = true
                keep(entry, for: app)
            }
            await supportLog?.record(.quitOffice, .prepare, .failed, app: app, error: error, started: preparationStarted)
            preparationWarnings.append("\(app.displayName): \(error.localizedDescription)")
        }
    }
    let report = try await publishAndQuit(saved, apps: candidates.map { $0.0 }, prepared: prepared,
                                          root: root, supportLog: supportLog, previous: previous,
                                          canPublish: canPublish) { app, entry, root in
        guard let process = processes[app] else { throw Failure("Missing captured process.") }
        return try await quitCapturedHost(app, entry: entry, root: root, process: process)
    }
    let warnings = preparationWarnings + report.warnings
    if !report.failures.isEmpty { throw OfficeRecoveryNotice(kind: .incompleteQuit, details: (report.failures + warnings).joined(separator: "\n")) }
    if !warnings.isEmpty { throw OfficeRecoveryNotice(kind: .unverifiedQuit, details: warnings.joined(separator: "\n")) }
    return "Office session saved and closed"
}

func publishAndQuit(_ session: PlannedSession, apps: [Office], prepared: Set<Office>, root: URL,
                    supportLog: SupportLog? = nil, previous: PlannedSession? = nil, canPublish: Bool = true,
                    stop: @escaping (Office, PlannedHost?, URL) async throws -> [String]) async throws -> OfficeQuitReport {
    var report = OfficeQuitReport()
    var published: PlannedSession?
    if canPublish, !session.hosts.isEmpty {
        do {
            try session.write(root)
            published = session
            await supportLog?.record(.quitOffice, .checkpoint, .succeeded)
        } catch {
            report.warnings.append("The recovery checkpoint could not be published. Office was asked to quit anyway.")
            await supportLog?.record(.quitOffice, .checkpoint, .failed, error: error)
        }
    }
    let checkpoint = published
    let closeStarted = ContinuousClock.now
    try await runHostOperations(apps, perform: { app in
        var notes: [String] = []
        var entry = checkpoint?.hosts[app.rawValue]
        let stage = preparingFile(app, in: root)
        if let generation = entry?.generation, FileManager.default.fileExists(atPath: stage.path) {
            do {
                let staged = try JSONDecoder().decode(PlannedHost.self, from: Data(contentsOf: stage))
                guard staged.generation == generation else { throw Failure("Another recovery checkpoint was preserved.") }
                try FileManager.default.removeItem(at: stage)
            } catch {
                entry = nil
                notes.append(error.localizedDescription)
            }
        }
        notes += try await stop(app, prepared.contains(app) ? entry : nil, root)
        return .finished(notes)
    }) { app, outcome in
        switch outcome {
        case .success(let notes):
            if notes.isEmpty, prepared.contains(app), let older = previous?.hosts[app.rawValue],
               let replacement = checkpoint?.hosts[app.rawValue] {
                retireSupersededEditorInventory(app, previous: older, replacement: replacement, root: root)
            }
            let warning = notes.isEmpty ? nil : OfficeRecoveryNotice(kind: .unverifiedQuit, details: notes.joined(separator: "\n"))
            await supportLog?.record(.quitOffice, .close, .succeeded, app: app, error: warning, started: closeStarted)
            report.warnings += notes.map { "\(app.displayName): \($0)" }
        case .failure(let error):
            if error is CancellationError { throw error }
            if var candidate = published, var entry = candidate.hosts[app.rawValue] {
                entry.quitIncomplete = true
                candidate.hosts[app.rawValue] = entry
                do { try published?.publish(candidate, to: root) }
                catch { report.warnings.append("\(app.displayName): The failed quit could not be recorded.") }
            }
            await supportLog?.record(.quitOffice, .close, .failed, app: app, error: error, started: closeStarted)
            report.failures.append("\(app.displayName): \(error.localizedDescription)")
        }
    }
    return report
}

func checkpointForResume(_ current: PlannedHost, _ staged: PlannedHost) -> PlannedHost {
    if staged.carriedEditorGenerations?.contains(current.generation) == true || current.resumedLaunch != nil {
        return staged
    }
    return current
}

func resumePlannedOffice(root: URL = plannedSessionRoot,
                         authorize customAuthorization: ((Office) async throws -> Void)? = nil,
                         supportLog: SupportLog? = nil) async throws -> String {
    let authorize: (Office) async throws -> Void = customAuthorization ?? { try await AutomationSetup().requireForCommand($0) }
    let lock = try checkpointLock(root)
    defer { withExtendedLifetime(lock) {} }
    let interrupted = try interruptedHosts(in: root)
    var saved = try PlannedSession.read(root) ?? PlannedSession(version: 1, hosts: [:])
    saved.hosts.merge(interrupted, uniquingKeysWith: checkpointForResume)
    let monitorDirectory = root.deletingLastPathComponent().appendingPathComponent("Monitor", isDirectory: true)
    let monitored = Dictionary(uniqueKeysWithValues: Office.allCases.compactMap { app in
        savedMonitoredHistory(app, in: monitorDirectory).map { (app, $0) }
    })
    var errors: [String] = []
    var layoutIssues: [String] = []
    let legacyAvailable = root == plannedSessionRoot && FileManager.default.fileExists(atPath: wordSessionRoot.appendingPathComponent("state.json").path)
    let shouldResumeLegacyWord: Bool
    if legacyAvailable {
        do {
            let state = try wordMonitorState(wordSessionRoot)
            let completed = Office.word.running?.launchDate.flatMap { date in
                state?.resumedLaunch.map { abs($0 - date.timeIntervalSince1970) < 0.001 }
            } ?? false
            shouldResumeLegacyWord = state?.pending == true ||
                (saved.hosts.isEmpty && monitored[.word]?.hasRecovery != true && !completed && (state?.skippedCount ?? 0) == 0)
        } catch {
            shouldResumeLegacyWord = false
            errors.append("Word: " + error.localizedDescription)
        }
    } else { shouldResumeLegacyWord = false }
    let outstandingOutlook = saved.outstandingOutlook ?? []
    let hosts = saved.hosts
    let sources = Dictionary(uniqueKeysWithValues: Office.allCases.compactMap { app -> (Office, SessionRecoverySource)? in
        if app == .word && shouldResumeLegacyWord { return nil }
        var entry = hosts[app.rawValue]
        if let completed = entry, completed.resumedLaunch != nil,
           !FileManager.default.fileExists(atPath: preparedInventory(completed, app: app, in: root).path) {
            entry = nil
        }
        let legacyDate = entry.flatMap { checkpointDate($0, app: app, root: root) }
        return latestRecoverySource(planned: entry, monitored: monitored[app], legacyPlannedDate: legacyDate).map { (app, $0) }
    })
    let apps = Office.allCases.filter { sources[$0] != nil || ($0 == .word && shouldResumeLegacyWord) }
    guard !apps.isEmpty || !outstandingOutlook.isEmpty || legacyAvailable else {
        throw Failure("No saved Office session.")
    }
    // Hosts launch independently. Editor recovery starts with local files and
    // checks Automation only when it needs to use the native scripting adapter.
    let restoreStarted = ContinuousClock.now
    let metrics = Dictionary(uniqueKeysWithValues: apps.map { ($0, RecoveryMetrics()) })
    let topology = await MainActor.run { EditorDisplayTopology.current() }
    try await runHostOperations(apps, perform: { app -> HostOperation<HostRestoreReceipt?> in
        if app == .word && shouldResumeLegacyWord {
            return .foreground {
                guard let wordLock = try WordCommandLock(wordSessionRoot) else { throw Failure("Word recovery is in progress.") }
                defer { withExtendedLifetime(wordLock) {} }
                try await authorize(.word)
                try await resumeWordSession(root: wordSessionRoot)
                return nil
            }
        }
        if sources[app] == .monitored, let history = monitored[app] {
            if let customAuthorization { try await customAuthorization(app) }
            let recoveryFile = monitorDirectory.appendingPathComponent(app.rawValue + "-before-restore.json")
            if let outlook = history.outlook { try persist(outlook, to: recoveryFile) }
            if app == .outlook, !outstandingOutlook.isEmpty {
                return .foreground {
                    try await restoreOutlookSession(from: recoveryFile, authorizeOnLaunch: true, metrics: metrics[app])
                    return nil
                }
            }
            return try await beginMonitoredRecovery(app, history: history, outlookFile: recoveryFile, metrics: metrics[app]).map { skipped in
                if skipped > 0 { throw RecoveryItemsSkipped(count: skipped) }
                return nil
            }
        }
        if sources[app] == nil { return .finished(nil) }
        guard let entry = hosts[app.rawValue] else { throw Failure("Missing host checkpoint.") }
        let folder = entry.directory(app, in: root)
        _ = try profileDestination(folder.path)
        let launchingWithoutWindows = entry.windows.isEmpty && app.running == nil
        let expectedPID: pid_t?
        if app == .outlook || customAuthorization != nil {
            try await authorize(app)
            expectedPID = nil
        } else {
            expectedPID = try await AutomationSetup().prepareRunningHost(app)
        }
        let (process, launch) = try runningHost(app)
        if let expectedPID, process.processIdentifier != expectedPID {
            throw Failure("The editor relaunched before recovery.")
        }
        return try await OfficeHostAdapter.forApp(app).resume(
            process, launch, folder, entry.positioned(using: monitored[app], on: topology),
            launchingWithoutWindows, !outstandingOutlook.isEmpty, metrics[app]
        ).map { Optional($0) }
    }, beforeForeground: {
        for prior in outstandingOutlook {
            do {
                let folder = prior.directory(.outlook, in: root)
                _ = try profileDestination(folder.path)
                try await authorize(.outlook)
                do { try await restoreOutlookSession(from: folder.appendingPathComponent("outlook.json"), metrics: metrics[.outlook]) }
                catch let partial as RecoveryItemsSkipped { errors.append("Outlook: " + partial.localizedDescription) }
                var candidate = saved
                candidate.outstandingOutlook?.removeAll { $0.generation == prior.generation }
                try saved.publish(candidate, to: root)
            } catch { errors.append("Outlook: " + error.localizedDescription) }
        }
    }) { app, result in
        let timing = metrics[app]?.snapshot
        let layoutFailure = timing?.windows.flatMap { $0.layoutIncomplete ? Failure($0.layoutIssue) : nil }
        if let layoutFailure { layoutIssues.append("\(app):\n\(layoutFailure.localizedDescription)") }
        do {
            if let receipt = try result.get(), var entry = hosts[app.rawValue] {
                receipt.record(in: &entry)
                var candidate = saved
                candidate.hosts[app.rawValue] = entry
                try saved.publish(candidate, to: root)
                if interrupted[app.rawValue]?.generation == entry.generation {
                    try FileManager.default.removeItem(at: preparingFile(app, in: root))
                }
                if let incomplete = receipt.incomplete { throw incomplete }
            }
            await supportLog?.record(.resumeOffice, .restore, layoutFailure == nil ? .succeeded : .failed,
                                     app: app, error: layoutFailure, started: restoreStarted, recovery: timing)
        } catch {
            await supportLog?.record(.resumeOffice, .restore, .failed, app: app, error: error, started: restoreStarted, recovery: timing)
            errors.append("\(app): \(error.localizedDescription)")
        }
        if sources[app] == .monitored, let history = monitored[app], let launch = app.running?.launchDate {
            do {
                let resumed = history.recordingReplay(boot: try bootID(), originalLaunch: launch,
                                                       originalExited: false, discoverLaunch: { nil })
                try persist(JSONEncoder().encode(resumed), to: monitoredHistoryFile(app, in: monitorDirectory))
            } catch { errors.append("\(app): \(error.localizedDescription)") }
        }
    }
    if !errors.isEmpty {
        throw OfficeRecoveryNotice(kind: .incompleteRestore, details: errors.joined(separator: "\n"),
                                   layoutDetails: layoutIssues.isEmpty ? nil : layoutIssues.joined(separator: "\n\n"))
    }
    if !layoutIssues.isEmpty { throw OfficeRecoveryNotice(kind: .layoutOnly, details: layoutIssues.joined(separator: "\n\n")) }
    return "Saved Office session restored"
}
