import AppKit
import Darwin

struct History: Codable {
    let boot: String
    let launch: Date
    var windows: [Window]
    var running: Bool
    var setupOnly: Bool?
    var outlook: Data? = nil

    var hasRecovery: Bool { !windows.isEmpty || outlook != nil }

    func openedForSetup(launch date: Date, observedSetupLaunch: Date?) -> Bool {
        launch == date ? setupOnly == true : observedSetupLaunch == date
    }

    func holdingSetupLaunch(boot: String, launch: Date) -> History {
        History(boot: boot, launch: launch, windows: windows, running: false, setupOnly: true, outlook: outlook)
    }
}

private func bootID() throws -> String {
    var bytes = [CChar](repeating: 0, count: 128)
    var size = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else {
        throw Failure("Cannot identify this macOS boot session")
    }
    return String(cString: bytes)
}

private func isPrivateRecoveryFile(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.standardizedFileURL.path.hasPrefix(officeSupportDirectory.standardizedFileURL.path + "/")
}

func watch(_ directory: URL, wordRoot: URL = wordSessionRoot, setupLaunches: [Office: Date] = [:],
           supportLog: SupportLog? = nil,
           replayOutlook: (URL) async throws -> Void = { try await restoreOutlookSession(from: $0, automatic: true) },
           restoreCheckpoint: (Snapshot) async throws -> Void = restore) async throws {
    guard AXIsProcessTrusted() else { throw Failure("Accessibility access is required for monitoring") }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let lock = open(directory.appendingPathComponent("monitor.lock").path,
                    O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard lock >= 0 else { throw Failure("Cannot lock the monitor directory") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure("Monitor already running") }
    let boot = try bootID()
    var emptySince: [Office: Date] = [:]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let events = await MainActor.run { MonitorEvents() }
    let stream = await MainActor.run { events.stream }
    defer { Task { @MainActor in events.stop() } }
    for await _ in stream {
        try Task.checkCancellation()
        let pending = await MainActor.run { events.takePending() }
        for app in Office.allCases where pending.contains(app) {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(app.rawValue + ".json")
            do {
                let sessionsRoot = wordRoot.deletingLastPathComponent().appendingPathComponent("Sessions")
                // The first planned Quit can create Sessions while an automatic restore awaits Office.
                // Take the same lock even on a fresh profile, before sampling the current instance.
                guard let coordinatorLock = try WordCommandLock(sessionsRoot) else { continue }
                defer { withExtendedLifetime(coordinatorLock) {} }
                let commandLock = app == .word ? try WordCommandLock(wordRoot) : nil
                defer { withExtendedLifetime(commandLock) {} }
                if app == .word && commandLock == nil { continue }
                let process = app.running
                await MainActor.run { events.track(app, process: process) }
                let staged = try interruptedHost(app, in: sessionsRoot)
                if let staged, !staged.canMonitorOpenHost(process) { continue }
                let session = try PlannedSession.read(sessionsRoot)
                let host = session?.hosts[app.rawValue]
                if let host, host.resumedLaunch == nil, !host.canMonitorOpenHost(process) { continue }
                let planned = app == .word ? try wordMonitorState(wordRoot) : nil
                if planned?.pending == true { continue }
                let oldData = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
                var old = try oldData.map { try JSONDecoder().decode(History.self, from: $0) }
                old?.windows.removeAll { isPrivateRecoveryFile($0.file) }
                let newBoot = old.map { $0.boot != boot } ?? false
                let relaunched = process?.launchDate.map { old?.launch != $0 } ?? false
                let explicitResume = process?.launchDate.map { date in
                    (host?.resumedLaunch?.timeIntervalSince1970 ?? planned?.resumedLaunch).map { abs($0 - date.timeIntervalSince1970) < 0.01 } ?? false
                } ?? false
                let pendingSession = session?.hosts.values.contains { $0.resumedLaunch == nil } == true
                    || session?.outstandingOutlook?.isEmpty == false
                // A receipt is for one launch. While a sibling is pending, it must not
                // authorize replay of a captured editor after a crash or another boot.
                let holdReplay = staged != nil || (pendingSession && (host != nil || newBoot))
                let openedForSetup = process?.launchDate.map { date in
                    old?.openedForSetup(launch: date, observedSetupLaunch: setupLaunches[app]) ?? false
                } ?? false
                if let prior = old, prior.hasRecovery, !explicitResume, !holdReplay, !openedForSetup,
                   (newBoot && prior.running || process != nil && relaunched) {
                    let recoveryFile = directory.appendingPathComponent(app.rawValue + "-before-restore.json")
                    let state = Snapshot(version: 1, captured: Date(), apps: [app.rawValue: prior.windows], failures: [:])
                    let checkpoint = try prior.outlook ?? encoder.encode(state)
                    try persist(checkpoint, to: recoveryFile)
                    do {
                        if app == .outlook, prior.outlook != nil {
                            try await replayOutlook(recoveryFile)
                        } else {
                            try await restoreCheckpoint(state)
                        }
                        try Task.checkCancellation()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        print("\(app): previous checkpoint retained (\(error.localizedDescription))")
                        await supportLog?.record(.monitoring, .restore, .failed, app: app, error: error)
                        // Keep this failed attempt independent of both the live inventory and
                        // the next launch's before-restore file. Successful replays need no archive.
                        let archive = directory.appendingPathComponent(app.rawValue + "-partial-" + UUID().uuidString + ".json")
                        try persist(checkpoint, to: archive)
                    }
                    guard let launch = app.running?.launchDate else {
                        let suspended = History(boot: boot, launch: prior.launch, windows: prior.windows, running: false, outlook: prior.outlook)
                        try encoder.encode(suspended).write(to: file, options: .atomic)
                        continue
                    }
                    let resumed = History(boot: boot, launch: launch, windows: prior.windows, running: true, outlook: prior.outlook)
                    try encoder.encode(resumed).write(to: file, options: .atomic)
                    emptySince[app] = nil
                    continue
                }
                guard let process, let launch = process.launchDate else {
                    emptySince[app] = nil
                    if var previous = old, previous.running {
                        previous.running = false
                        try encoder.encode(previous).write(to: file, options: .atomic)
                    }
                    continue
                }
                let currentWindows = try windows(process)
                await MainActor.run { events.update(app, windows: currentWindows) }
                let entries: [Window]
                var outlook: Data?
                switch app {
                case .outlook:
                    entries = []
                    if !openedForSetup && !currentWindows.isEmpty {
                        outlook = try await captureAutomaticOutlook(process, file: file)
                    }
                default:
                    entries = try await captureEditorWindows(app, views: currentWindows, process: process)
                        .filter { !isPrivateRecoveryFile($0.file) }
                }
                try Task.checkCancellation()
                let latest = History(boot: boot, launch: launch, windows: entries, running: true, outlook: outlook)
                // Opening an editor only to review permission must not replay or clear its prior files.
                if openedForSetup, !latest.hasRecovery, let prior = old, prior.hasRecovery {
                    let held = prior.holdingSetupLaunch(boot: boot, launch: launch)
                    let data = try encoder.encode(held)
                    if data != oldData { try data.write(to: file, options: .atomic) }
                    continue
                }
                if !latest.hasRecovery, old?.hasRecovery == true, !(explicitResume && (relaunched || newBoot)) {
                    // Office can drop its windows before its process exits.
                    if emptySince[app] == nil {
                        emptySince[app] = Date()
                        await MainActor.run { events.confirmEmptyLater(app) }
                    }
                    if Date().timeIntervalSince(emptySince[app]!) < 20 { continue }
                } else { emptySince[app] = nil }
                let data = try encoder.encode(latest)
                if data != oldData { try data.write(to: file, options: .atomic) }
            } catch is CancellationError {
                throw CancellationError()
            } catch { print("\(app): retained previous checkpoint (\(error.localizedDescription))") }
        }
    }
}
