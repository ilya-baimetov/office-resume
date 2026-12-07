import AppKit

let plannedSessionRoot = officeSupportDirectory.appendingPathComponent("Sessions", isDirectory: true)

struct PlannedHost: Codable {
    let generation: UUID
    let launch: Date
    let pid: Int32
    var windows: [Window]
    var resumedLaunch: Date?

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

    // A second Quit should retain an unopened host from a partially restored session.
    func pendingHosts() -> [String: PlannedHost] {
        hosts.filter { $0.value.resumedLaunch == nil }
    }
}

private func checkpointLock(_ root: URL) throws -> WordCommandLock {
    _ = try profileDestination(root.path)
    guard let lock = try WordCommandLock(root) else {
        throw Failure("Another Office session command is in progress.")
    }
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
private func runningHost(_ app: Office) async throws -> (NSRunningApplication, Date) {
    for attempt in 0..<10 {
        if let process = app.running, !process.isTerminated, let date = process.launchDate { return (process, date) }
        if attempt < 9 { try await Task.sleep(nanoseconds: 100_000_000) }
    }
    throw Failure("Cannot identify the running " + app.displayName + " instance.")
}

private func quitCapturedHost(_ app: Office, entry: PlannedHost, root: URL) async throws {
    let (process, _) = try await runningHost(app)
    guard entry.matches(process) else { throw Failure("The application was restarted during capture. Its new windows were left open.") }
    let folder = entry.directory(app, in: root)
    if app == .outlook {
        try validateOutlookBeforeQuit(at: folder.appendingPathComponent("outlook.json"))
    } else {
        try await closeEditorDocuments(app, in: folder)
    }
    // Launch Services can briefly omit a live host while its last window closes.
    // Keep checking the exact process captured before document close.
    if process.isTerminated { return }
    let exit = DispatchSource.makeProcessSource(identifier: process.processIdentifier, eventMask: .exit, queue: .global())
    let (events, completion) = AsyncStream<Bool>.makeStream()
    exit.setEventHandler { completion.yield(true) }
    exit.activate()
    let timeout = DispatchWorkItem { completion.yield(false) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
    defer { timeout.cancel(); exit.cancel(); completion.finish() }
    if process.isTerminated { return }
    guard process.terminate() else { throw Failure("The application declined to quit.") }
    for await exited in events {
        if exited || process.isTerminated { return }
        break
    }
    throw Failure("The application is still open. Its checkpoint was retained.")
}

enum HostOperation<T> {
    case finished(T)
    case foreground(() async throws -> T)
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
                         generation: UUID, root: URL) async throws -> HostOperation<PlannedHost> {
    try await AutomationSetup().requireForCommand(app, capturedPID: process.processIdentifier)
    // Preserve the only copy of pending work, even after a manual relaunch.
    let stagedURL = preparingFile(app, in: root)
    if app != .outlook, var old = previous {
        guard old.matches(process) else { throw Failure("Resume the saved session first.") }
        old.refreshEditorViews(try windows(process).map(record), captureDirectory: old.directory(app, in: root))
        try await prepareEditorSession(app, in: old.directory(app, in: root))
        return .finished(old)
    } else {
        guard let launch = process.launchDate else { throw Failure("Cannot identify the running application.") }
        // Save As can rebind an untitled document before later items finish.
        // Persist its staging location first so a retry uses the same inventory.
        let staged: PlannedHost?
        if FileManager.default.fileExists(atPath: stagedURL.path) {
            staged = try JSONDecoder().decode(PlannedHost.self, from: Data(contentsOf: stagedURL))
        } else { staged = nil }
        let entry: PlannedHost
        if var staged, staged.matches(process) {
            if app != .outlook {
                staged.refreshEditorViews(try windows(process).map(record), captureDirectory: staged.directory(app, in: root))
                try persist(JSONEncoder().encode(staged), to: stagedURL)
            }
            entry = staged
        } else {
            if let staged, FileManager.default.fileExists(atPath: preparedInventory(staged, app: app, in: root).path) {
                throw Failure("Resume the interrupted session first.")
            }
            entry = PlannedHost(generation: generation, launch: launch, pid: process.processIdentifier,
                                windows: try windows(process).map(record), resumedLaunch: nil)
            try persist(JSONEncoder().encode(entry), to: stagedURL)
        }
        let folder = entry.directory(app, in: root)
        _ = try profileDestination(folder.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if app == .outlook {
            // A failed first capture may leave an empty staging directory.
            func discardEmptyStage() throws {
                if rmdir(folder.path) == 0 {
                    try FileManager.default.removeItem(at: stagedURL)
                    _ = rmdir(folder.deletingLastPathComponent().path)
                }
            }
            do {
                let finish = try beginOutlookCapture(at: folder.appendingPathComponent("outlook.json"))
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
        }
        try await prepareEditorSession(app, in: folder)
        return .finished(entry)
    }
}

func quitPlannedOffice(root: URL = plannedSessionRoot, apps: [Office] = Office.allCases, supportLog: SupportLog? = nil) async throws -> String {
    let lock = try checkpointLock(root)
    defer { withExtendedLifetime(lock) {} }
    let previous = try PlannedSession.read(root)
    let candidates = apps.compactMap { app in app.running.map { (app, $0) } }
    guard !candidates.isEmpty else { return "Office is already closed" }
    let generation = UUID()
    var saved = PlannedSession(version: 1, hosts: previous?.pendingHosts() ?? [:])
    saved.outstandingOutlook = previous?.outstandingOutlook
    var ready: [Office] = []
    var errors: [String] = []
    let processes = Dictionary(uniqueKeysWithValues: candidates)
    let previousHosts = saved.hosts
    try await runHostOperations(candidates.map { $0.0 }, perform: { app in
        guard let process = processes[app] else { throw Failure("The application closed before preparation.") }
        return try await prepareHost(app, process: process, previous: previousHosts[app.rawValue],
                                     generation: generation, root: root)
    }) { app, outcome in
        switch outcome {
        case .success(let entry):
            await supportLog?.record(.quitOffice, .prepare, .succeeded, app: app)
            if app == .outlook, let prior = previousHosts[app.rawValue], prior.generation != entry.generation {
                saved.outstandingOutlook = (saved.outstandingOutlook ?? []) + [prior]
            }
            saved.hosts[app.rawValue] = entry
            ready.append(app)
        case .failure(let error):
            await supportLog?.record(.quitOffice, .prepare, .failed, app: app, error: error)
            errors.append("\(app): \(error.localizedDescription)")
        }
    }
    // Publish before closing even a single host. A failed write leaves every host running.
    errors += try await publishAndQuit(saved, ready: ready, root: root, supportLog: supportLog, stop: quitCapturedHost)
    if !errors.isEmpty { throw Failure(errors.joined(separator: "\n")) }
    return "Office session saved and closed"
}

func publishAndQuit(_ session: PlannedSession, ready: [Office], root: URL, supportLog: SupportLog? = nil,
                    stop: @escaping (Office, PlannedHost, URL) async throws -> Void) async throws -> [String] {
    guard !ready.isEmpty else { return [] }
    do {
        try session.write(root)
        await supportLog?.record(.quitOffice, .checkpoint, .succeeded)
    } catch {
        await supportLog?.record(.quitOffice, .checkpoint, .failed, error: error)
        throw error
    }
    var failures: [String] = []
    try await runHostOperations(ready, perform: { app in
        guard let entry = session.hosts[app.rawValue] else { throw Failure("Missing host checkpoint.") }
        let stage = preparingFile(app, in: root)
        if FileManager.default.fileExists(atPath: stage.path) {
            let staged = try JSONDecoder().decode(PlannedHost.self, from: Data(contentsOf: stage))
            guard staged.generation == entry.generation else { throw Failure("Another recovery checkpoint needs attention.") }
            try FileManager.default.removeItem(at: stage)
        }
        try await stop(app, entry, root)
        return .finished(())
    }) { app, outcome in
        switch outcome {
        case .success:
            await supportLog?.record(.quitOffice, .close, .succeeded, app: app)
        case .failure(let error):
            await supportLog?.record(.quitOffice, .close, .failed, app: app, error: error)
            failures.append("\(app): \(error.localizedDescription)")
        }
    }
    return failures
}

func resumePlannedOffice(root: URL = plannedSessionRoot,
                         authorize customAuthorization: ((Office) async throws -> Void)? = nil,
                         supportLog: SupportLog? = nil) async throws -> String {
    let authorize: (Office) async throws -> Void = customAuthorization ?? { try await AutomationSetup().requireForCommand($0) }
    let lock = try checkpointLock(root)
    defer { withExtendedLifetime(lock) {} }
    let interrupted = try interruptedHosts(in: root)
    var saved = try PlannedSession.read(root) ?? PlannedSession(version: 1, hosts: [:])
    saved.hosts.merge(interrupted) { current, staged in current.resumedLaunch == nil ? current : staged }
    var errors: [String] = []
    let legacyAvailable = root == plannedSessionRoot && FileManager.default.fileExists(atPath: wordSessionRoot.appendingPathComponent("state.json").path)
    if legacyAvailable {
        do {
            let state = try wordMonitorState(wordSessionRoot)
            let completed = Office.word.running?.launchDate.flatMap { date in
                state?.resumedLaunch.map { abs($0 - date.timeIntervalSince1970) < 0.001 }
            } ?? false
            if state?.pending == true || (saved.hosts.isEmpty && !completed) {
                guard let wordLock = try WordCommandLock(wordSessionRoot) else { throw Failure("Word recovery is in progress.") }
                defer { withExtendedLifetime(wordLock) {} }
                try await authorize(.word)
                try await resumeWordSession(root: wordSessionRoot)
            }
        } catch { errors.append("Word: " + error.localizedDescription) }
    }
    guard !saved.hosts.isEmpty || legacyAvailable else { throw Failure("No saved Office session.") }
    let outstandingOutlook = saved.outstandingOutlook ?? []
    // Launch Services can start independent hosts in the background. Finish launching
    // before the first focus-sensitive restore. Each host still gets its own permission
    // check and receipt.
    let coldHosts = Office.allCases.filter { app in
        guard let entry = saved.hosts[app.rawValue], app.running == nil,
              (try? profileDestination(entry.directory(app, in: root).path)) != nil else { return false }
        return FileManager.default.fileExists(atPath: preparedInventory(entry, app: app, in: root).path)
    }
    if customAuthorization == nil && coldHosts.count > 1 {
        await withTaskGroup(of: Void.self) { group in
            for app in coldHosts {
                group.addTask { @MainActor in
                    let setup = AutomationSetup()
                    if app.running == nil, let url = setup.installed(app) { _ = try? await setup.open(url) }
                }
            }
        }
    }
    let hosts = saved.hosts
    let apps = Office.allCases.filter { hosts[$0.rawValue] != nil }
    try await runHostOperations(apps, perform: { app -> HostOperation<Date> in
        guard let entry = hosts[app.rawValue] else { throw Failure("Missing host checkpoint.") }
        let folder = entry.directory(app, in: root)
        _ = try profileDestination(folder.path)
        let launchingWithoutWindows = entry.windows.isEmpty && (coldHosts.contains(app) || app.running == nil)
        try await authorize(app)
        let (process, launch) = try await runningHost(app)
        func confirmLaunch() throws -> Date {
            guard !process.isTerminated else { throw Failure("The application closed during recovery.") }
            return launch
        }
        if app == .outlook {
            let file = folder.appendingPathComponent("outlook.json")
            // Recovery generations share Outlook windows and Drafts selection.
            // Finish older generations before restoring the latest Outlook state.
            if !outstandingOutlook.isEmpty {
                return .foreground {
                    try await restoreOutlookSession(from: file)
                    return try confirmLaunch()
                }
            }
            let finish = try await beginOutlookRestore(from: file)
            return .foreground {
                try finish()
                return try confirmLaunch()
            }
        }
        try await resumeEditorSession(app, from: folder, capturedWithoutWindows: launchingWithoutWindows)
        let paths = entry.windows.compactMap { $0.file?.standardizedFileURL }
        if app != .excel, Set(paths).count < paths.count {
            return .foreground {
                try await restoreNamedViews(app: app, entry: entry, process: process)
                return try confirmLaunch()
            }
        }
        try await restoreNamedViews(app: app, entry: entry, process: process)
        return .finished(try confirmLaunch())
    }, beforeForeground: {
        for prior in outstandingOutlook {
            do {
                let folder = prior.directory(.outlook, in: root)
                _ = try profileDestination(folder.path)
                try await authorize(.outlook)
                try await restoreOutlookSession(from: folder.appendingPathComponent("outlook.json"))
                saved.outstandingOutlook?.removeAll { $0.generation == prior.generation }
                try saved.write(root)
            } catch { errors.append("Outlook: " + error.localizedDescription) }
        }
    }) { app, result in
        guard var entry = hosts[app.rawValue] else { return }
        do {
            entry.resumedLaunch = try result.get()
            saved.hosts[app.rawValue] = entry
            try saved.write(root)
            if interrupted[app.rawValue]?.generation == entry.generation {
                try FileManager.default.removeItem(at: preparingFile(app, in: root))
            }
            await supportLog?.record(.resumeOffice, .restore, .succeeded, app: app)
        } catch {
            await supportLog?.record(.resumeOffice, .restore, .failed, app: app, error: error)
            errors.append("\(app): \(error.localizedDescription)")
            if entry.resumedLaunch != nil {
                entry.resumedLaunch = nil
                saved.hosts[app.rawValue] = entry
                try saved.write(root)
            }
        }
    }
    if !errors.isEmpty { throw Failure(errors.joined(separator: "\n")) }
    return "Saved Office session restored"
}
