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

    func recordingReplay(boot: String, originalLaunch: Date?, originalExited: Bool,
                         discoverLaunch: () -> Date?) -> History {
        // On a new boot the restore itself can launch Office. An existing recipient
        // keeps its own receipt even if it exits or disappears from Launch Services.
        let date = originalLaunch ?? (originalExited ? nil : discoverLaunch())
        return History(boot: boot, launch: date ?? launch, windows: windows,
                       running: date != nil && !originalExited, outlook: outlook)
    }
}

func captureMonitoredOutlook(windows: [AXUIElement], openedForSetup: Bool,
                             observe: ([AXUIElement]) async -> Void,
                             capture: () async throws -> (data: Data?, cache: OutlookAutomaticCache?))
async rethrows -> (data: Data?, cache: OutlookAutomaticCache?) {
    await observe(windows)
    guard !openedForSetup && !windows.isEmpty else { return (nil, nil) }
    return try await capture()
}

func bootID() throws -> String {
    var bytes = [CChar](repeating: 0, count: 128)
    var size = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else {
        throw Failure("Cannot identify this macOS boot session")
    }
    return String(cString: bytes)
}

func currentMonitoredHistory(for app: Office, launch: Date, in directory: URL) -> History? {
    let file = directory.appendingPathComponent(app.rawValue + ".json")
    guard let data = try? Data(contentsOf: file), let history = try? JSONDecoder().decode(History.self, from: data),
          history.running, history.setupOnly != true, history.launch == launch, history.boot == (try? bootID()) else { return nil }
    return history
}

private func isPrivateRecoveryFile(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.standardizedFileURL.path.hasPrefix(officeSupportDirectory.standardizedFileURL.path + "/")
}

func watch(_ directory: URL, wordRoot: URL = wordSessionRoot, setupLaunches: [Office: Date] = [:],
           supportLog: SupportLog? = nil,
           replayOutlook: (URL) async throws -> Void = { try await restoreOutlookSession(from: $0, authorizeOnLaunch: true) },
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
    var outlookCache: OutlookAutomaticCache?
    var preparedAttempts: [Office: Date] = [:]
    var timedCapture: [Office: Date] = [:]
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
                let process = await events.process(for: app)
                let launch = process?.launchDate
                let staged = try interruptedHost(app, in: sessionsRoot)
                if let staged, !staged.canMonitorOpenHost(process) { continue }
                let session = try PlannedSession.read(sessionsRoot)
                let host = session?.hosts[app.rawValue]
                let planned = app == .word ? try wordMonitorState(wordRoot) : nil
                if planned?.pending == true { continue }
                let oldData = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
                var old = try oldData.map { try JSONDecoder().decode(History.self, from: $0) }
                old?.windows.removeAll { isPrivateRecoveryFile($0.file) }
                let newBoot = old.map { $0.boot != boot } ?? false
                let relaunched = launch.map { old?.launch != $0 } ?? false
                let explicitResume = launch.map { date in
                    (host?.resumedLaunch?.timeIntervalSince1970 ?? planned?.resumedLaunch).map { abs($0 - date.timeIntervalSince1970) < 0.01 } ?? false
                } ?? false
                let pendingSession = session?.hosts.values.contains { $0.resumedLaunch == nil } == true
                    || session?.outstandingOutlook?.isEmpty == false
                // A receipt is for one launch. While a sibling is pending, it must not
                // authorize replay of a captured editor after a crash or another boot.
                let holdReplay = staged != nil || (pendingSession && (host != nil || newBoot))
                let openedForSetup = launch.map { date in
                    old?.openedForSetup(launch: date, observedSetupLaunch: setupLaunches[app]) ?? false
                } ?? false
                if let session, let host, let process, let launch, staged == nil,
                   shouldRecoverPreparedHost(host, launch: launch, openedForSetup: openedForSetup),
                   app != .outlook || session.outstandingOutlook?.isEmpty != false {
                    guard preparedAttempts[app] != launch else { continue }
                    preparedAttempts[app] = launch
                    // Stamp the recipient before the shared replay so a partially
                    // opened host cannot also run the older monitor checkpoint.
                    let recipient = History(boot: boot, launch: launch, windows: host.windows,
                                            running: true, outlook: old?.outlook)
                    try encoder.encode(recipient).write(to: file, options: .atomic)
                    let started = ContinuousClock.now
                    do {
                        let skipped = try await recoverPreparedHost(app, entry: host, process: process,
                                                                     root: sessionsRoot, session: session)
                        let error = skipped > 0 ? RecoveryItemsSkipped(count: skipped) : nil
                        await supportLog?.record(.monitoring, .restore, error == nil ? .succeeded : .failed,
                                                 app: app, error: error, started: started)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        await supportLog?.record(.monitoring, .restore, .failed, app: app, error: error, started: started)
                        throw error
                    }
                    emptySince[app] = nil
                    if app == .outlook { outlookCache = nil }
                    continue
                }
                if let host, host.resumedLaunch == nil, !host.canMonitorOpenHost(process) { continue }
                if let prior = old, prior.hasRecovery, !explicitResume, !holdReplay, !openedForSetup,
                   (newBoot && prior.running || process != nil && relaunched) {
                    let recoveryFile = directory.appendingPathComponent(app.rawValue + "-before-restore.json")
                    let state = Snapshot(version: 1, captured: Date(), apps: [app.rawValue: prior.windows], failures: [:])
                    let checkpoint = try prior.outlook ?? encoder.encode(state)
                    try persist(checkpoint, to: recoveryFile)
                    let started = ContinuousClock.now
                    do {
                        if app == .outlook, prior.outlook != nil {
                            try await replayOutlook(recoveryFile)
                        } else {
                            try await restoreCheckpoint(state)
                        }
                        try Task.checkCancellation()
                        await supportLog?.record(.monitoring, .restore, .succeeded, app: app, started: started)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        print("\(app): previous checkpoint retained (\(error.localizedDescription))")
                        await supportLog?.record(.monitoring, .restore, .failed, app: app, error: error, started: started)
                        // Keep this failed attempt independent of both the live inventory and
                        // the next launch's before-restore file. Successful replays need no archive.
                        let archive = directory.appendingPathComponent(app.rawValue + "-partial-" + UUID().uuidString + ".json")
                        try persist(checkpoint, to: archive)
                    }
                    let resumed = await MainActor.run {
                        prior.recordingReplay(boot: boot, originalLaunch: launch, originalExited: process?.isTerminated == true) {
                            events.process(for: app)?.launchDate
                        }
                    }
                    try encoder.encode(resumed).write(to: file, options: .atomic)
                    emptySince[app] = nil
                    if app == .outlook { outlookCache = nil }
                    continue
                }
                guard let process, let launch else {
                    emptySince[app] = nil
                    if app == .outlook { outlookCache = nil }
                    if var previous = old, previous.running {
                        previous.running = false
                        try encoder.encode(previous).write(to: file, options: .atomic)
                    }
                    continue
                }
                let captureStarted = ContinuousClock.now
                let currentWindows = try windows(process)
                let entries: [Window]
                var captureIncomplete = false
                var outlook: Data?
                switch app {
                case .outlook:
                    entries = []
                    let captured = try await captureMonitoredOutlook(windows: currentWindows, openedForSetup: openedForSetup) {
                        await events.update(app, windows: $0)
                    } capture: {
                        try await captureAutomaticOutlook(process, file: file, views: currentWindows, cache: outlookCache)
                    }
                    outlook = captured.data
                    outlookCache = captured.cache
                default:
                    let capture = await captureEditorWindows(app, views: currentWindows, process: process)
                    captureIncomplete = capture.incomplete
                    let previous = old?.launch == launch ? old?.windows ?? [] : []
                    entries = capture.reconciling(with: previous).filter { !isPrivateRecoveryFile($0.file) }
                    // Read editor document identities before registering layout notifications.
                    await events.update(app, windows: currentWindows)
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
                if !openedForSetup, !currentWindows.isEmpty, timedCapture[app] != launch {
                    timedCapture[app] = launch
                    await supportLog?.record(.monitoring, .capture, captureIncomplete ? .failed : .succeeded,
                                             app: app, started: captureStarted)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch { print("\(app): retained previous checkpoint (\(error.localizedDescription))") }
        }
    }
}
