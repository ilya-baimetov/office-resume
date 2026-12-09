import AppKit
import CryptoKit
import Darwin

struct History: Codable {
    let boot: String
    let launch: Date
    var windows: [Window]
    var running: Bool
    var setupOnly: Bool?
    var outlook: Data? = nil
    var capturedAt: Date? = nil
    var displayLayouts: EditorDisplayLayouts? = nil

    var hasRecovery: Bool { !windows.isEmpty || outlook != nil }

    func openedForSetup(launch date: Date, observedSetupLaunch: Date?) -> Bool {
        launch == date ? setupOnly == true : observedSetupLaunch == date
    }

    func holdingSetupLaunch(boot: String, launch: Date) -> History {
        History(boot: boot, launch: launch, windows: windows, running: false, setupOnly: true, outlook: outlook,
                capturedAt: capturedAt, displayLayouts: displayLayouts)
    }

    func recordingReplay(boot: String, originalLaunch: Date?, originalExited: Bool,
                         discoverLaunch: () -> Date?) -> History {
        // On a new boot the restore itself can launch Office. An existing recipient
        // keeps its own receipt even if it exits or disappears from Launch Services.
        let date = originalLaunch ?? (originalExited ? nil : discoverLaunch())
        return History(boot: boot, launch: date ?? launch, windows: windows,
                       running: date != nil && !originalExited, outlook: outlook, capturedAt: capturedAt,
                       displayLayouts: displayLayouts)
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
    guard let history = try? MonitoredCheckpoint(app, in: directory).history,
          history.running, history.setupOnly != true, history.launch == launch, history.boot == (try? bootID()) else { return nil }
    return history
}

private func isPrivateRecoveryFile(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.standardizedFileURL.path.hasPrefix(officeSupportDirectory.standardizedFileURL.path + "/")
}

func monitoredHistoryFile(_ app: Office, in directory: URL) -> URL {
    directory.appendingPathComponent(app.rawValue + ".json")
}

func savedMonitoredHistory(_ app: Office, in directory: URL) -> History? {
    guard var history = try? MonitoredCheckpoint(app, in: directory).history,
          history.setupOnly != true else { return nil }
    history.removeUnusableItems(for: app)
    return history
}

struct MonitoredCheckpoint {
    let file: URL
    let data: Data?
    let history: History?

    var damaged: Bool { data != nil && history == nil }

    init(_ app: Office, in directory: URL) throws {
        file = monitoredHistoryFile(app, in: directory)
        do { data = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { data = nil }
        if let data, let decoded = try? JSONDecoder().decode(History.self, from: data) {
            if app == .outlook, let outlook = decoded.outlook, (try? checkpointEntries(outlook)) == nil {
                history = nil
            } else { history = decoded }
        } else { history = nil }
    }

    func publish(_ replacement: Data, confirmed: Bool, durable: Bool = false) throws {
        if damaged, let data {
            guard confirmed else { return }
            guard try Data(contentsOf: file) == data else { throw Failure("The damaged checkpoint changed during capture.") }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let preserved = file.deletingPathExtension().appendingPathExtension("damaged-\(digest).json")
            if FileManager.default.fileExists(atPath: preserved.path) {
                guard try Data(contentsOf: preserved) == data else { throw Failure("The damaged checkpoint backup could not be verified.") }
            } else {
                try persist(data, to: preserved)
            }
        }
        if durable { try persist(replacement, to: file) }
        else { try replacement.write(to: file, options: .atomic) }
    }
}

func namedWindowCoverage(_ windows: [Window]) -> [URL: Int] {
    Dictionary(grouping: windows.compactMap(\.file), by: namedLayoutURL).mapValues(\.count)
}

func supersededMonitorArchives(for app: Office, in directory: URL, capturedAt: Date,
                               coverage: [URL: Int]) -> [URL] {
    guard app != .outlook, !coverage.isEmpty,
          let entries = try? FileManager.default.contentsOfDirectory(at: directory,
              includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return [] }
    let prefix = app.rawValue + "-partial-"
    let before = app.rawValue + "-before-restore.json"
    return entries.filter { path in
        let name = path.lastPathComponent
        if name != before {
            guard name.hasPrefix(prefix), path.pathExtension == "json",
                  UUID(uuidString: String(path.deletingPathExtension().lastPathComponent.dropFirst(prefix.count))) != nil else { return false }
        }
        guard let values = try? path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size <= 1_048_576,
              let data = try? Data(contentsOf: path), let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
              saved.version == 1, saved.captured < capturedAt, saved.failures.isEmpty,
              saved.apps.count == 1, let windows = saved.apps[app.rawValue], !windows.isEmpty,
              windows.allSatisfy({ $0.file != nil && !isPrivateRecoveryFile($0.file) }) else { return false }
        return namedWindowCoverage(windows).allSatisfy { coverage[$0.key, default: 0] >= $0.value }
    }
}

private extension History {
    mutating func removeUnusableItems(for app: Office) {
        if app == .outlook { windows = [] }
        else {
            outlook = nil
            windows.removeAll { isPrivateRecoveryFile($0.file) }
        }
    }
}

func beginMonitoredRecovery(_ app: Office, history: History, outlookFile: URL,
                            metrics: RecoveryMetrics? = nil) async throws -> HostOperation<Void> {
    if app == .outlook {
        return try await beginOutlookRestore(from: outlookFile, authorizeOnLaunch: true, metrics: metrics)
    }
    let topology = await MainActor.run { EditorDisplayTopology.current() }
    let views = history.displayLayouts?.preferredWindows(history.windows, on: topology) ?? history.windows
    return try await beginNamedEditorCheckpoint(app, views: views, metrics: metrics)
}

enum MonitorRecoveryDecision: Equatable {
    case hold
    case capture
    case restorePrepared
    case restoreMonitored
}

func monitorRecoveryDecision(boot: String, launch: Date?, prior: History?, planned: PlannedHost?,
                             hasInterruptedQuit: Bool, hasOutstandingDrafts: Bool, openedForSetup: Bool,
                             explicitlyResumed: Bool) -> MonitorRecoveryDecision {
    // The caller handles an interrupted quit before asking for a replay decision.
    if hasInterruptedQuit { return .capture }
    if let planned, planned.resumedLaunch == nil {
        if let launch {
            if planned.automaticAttemptedLaunch == launch || planned.quitIncomplete == true { return .capture }
            if !hasOutstandingDrafts, shouldRecoverPreparedHost(planned, launch: launch, openedForSetup: openedForSetup) {
                return .restorePrepared
            }
        }
        return .hold
    }
    guard let prior, prior.hasRecovery, !explicitlyResumed, !openedForSetup, !hasOutstandingDrafts else { return .capture }
    // A newer completed restore invalidates older monitor windows for this host.
    // A different app's pending work has no bearing on this ordering.
    if let planned, let completed = planned.resumedLaunch {
        if prior.launch.timeIntervalSince(completed) < -0.01 { return .capture }
        if let observed = prior.capturedAt, let prepared = planned.capturedAt, observed < prepared { return .capture }
    }
    if (prior.boot != boot && prior.running) || (launch != nil && prior.launch != launch) { return .restoreMonitored }
    return .capture
}

func runMonitorLanes(_ stream: AsyncStream<Void>, takePending: @escaping () async -> Set<Office>,
                     observe: @escaping (Office, AsyncStream<Void>) async throws -> Void) async throws {
    let lanes = Dictionary(uniqueKeysWithValues: Office.allCases.map { ($0, AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))) })
    try await withThrowingTaskGroup(of: Void.self) { group in
        for (app, lane) in lanes {
            group.addTask { try await observe(app, lane.stream) }
        }
        group.addTask {
            defer { lanes.values.forEach { $0.continuation.finish() } }
            for await _ in stream {
                try Task.checkCancellation()
                for app in await takePending() { lanes[app]?.continuation.yield() }
            }
            try Task.checkCancellation()
        }
        for try await _ in group {}
    }
}

/// Independent window opens may overlap. Word's Window menu and Outlook's
/// native draft operations use exclusive focus after in-flight opens complete.
actor MonitorRecoveryCoordinator {
    private var opening = 0
    private var usingForeground = false
    private var waiting: [(foreground: Bool, continuation: CheckedContinuation<Void, Never>)] = []

    func recover<T>(_ begin: () async throws -> HostOperation<T>) async throws -> T {
        switch try await perform(foreground: false, begin) {
        case .finished(let result): return result
        case .foreground(let finish): return try await perform(foreground: true, finish)
        }
    }

    private func perform<T>(foreground: Bool, _ operation: () async throws -> T) async throws -> T {
        await withCheckedContinuation { continuation in
            waiting.append((foreground, continuation))
            admitWaiting()
        }
        defer {
            if foreground { usingForeground = false }
            else { opening -= 1 }
            admitWaiting()
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func admitWaiting() {
        while !usingForeground, let next = waiting.first, !next.foreground || opening == 0 {
            waiting.removeFirst()
            if next.foreground { usingForeground = true }
            else { opening += 1 }
            next.continuation.resume()
        }
    }

    func updatePendingHost(_ app: Office, generation: UUID, root: URL,
                           update: (inout PlannedHost) -> Void) throws {
        try Task.checkCancellation()
        guard var session = try PlannedSession.read(root), var host = session.hosts[app.rawValue],
              host.generation == generation, host.resumedLaunch == nil else {
            throw Failure("The saved Office session changed during recovery.")
        }
        update(&host)
        session.hosts[app.rawValue] = host
        try session.write(root)
    }
}

func watch(_ directory: URL, wordRoot: URL = wordSessionRoot, setupLaunches: [Office: Date] = [:],
           supportLog: SupportLog? = nil,
           replayOutlook: ((URL) async throws -> Void)? = nil,
           restoreCheckpoint: ((Snapshot) async throws -> Void)? = nil) async throws {
    guard AXIsProcessTrusted() else { throw Failure("Accessibility access is required for monitoring") }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let lock = open(directory.appendingPathComponent("monitor.lock").path,
                    O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard lock >= 0 else { throw Failure("Cannot lock the monitor directory") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure("Monitor already running") }
    let boot = try bootID()
    let sessionsRoot = wordRoot.deletingLastPathComponent().appendingPathComponent("Sessions")
    let coordinator = MonitorRecoveryCoordinator()
    let events = await MainActor.run { MonitorEvents() }
    let stream = await MainActor.run { events.stream }
    defer { Task { @MainActor in events.stop() } }
    try await runMonitorLanes(stream, takePending: { await events.takePending() }) { app, lane in
        var emptySince: Date?
        var outlookCache: OutlookAutomaticCache?
        var timedCapture: Date?
        var cleanedCoverage: [URL: Int]?
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for await _ in lane {
            try Task.checkCancellation()
            let file = monitoredHistoryFile(app, in: directory)
            do {
                // The first planned Quit can create Sessions while an automatic restore awaits Office.
                // Take the same lock even on a fresh profile, before sampling the current instance.
                guard let coordinatorLock = try WordCommandLock(sessionsRoot, shared: true) else { continue }
                defer { withExtendedLifetime(coordinatorLock) {} }
                let commandLock = app == .word ? try WordCommandLock(wordRoot) : nil
                defer { withExtendedLifetime(commandLock) {} }
                if app == .word && commandLock == nil { continue }
                let (process, topology) = await MainActor.run { (events.process(for: app), events.displayTopology) }
                let launch = process?.launchDate
                let staged = try interruptedHost(app, in: sessionsRoot)
                if let staged, !staged.canMonitorOpenHost(process) { continue }
                let session = try PlannedSession.read(sessionsRoot)
                let plannedHost = session?.hosts[app.rawValue]
                let planned = app == .word ? try wordMonitorState(wordRoot) : nil
                if planned?.pending == true { continue }
                let checkpoint = try MonitoredCheckpoint(app, in: directory)
                let oldData = checkpoint.data
                var old = checkpoint.history
                old?.removeUnusableItems(for: app)
                let monitorIsNewer = plannedHost.map { host in
                    old?.hasRecovery == true && monitorIsNewerThanPlan(old, host, app: app, root: sessionsRoot)
                } ?? false
                let host = monitorIsNewer ? nil : plannedHost
                let newBoot = old.map { $0.boot != boot } ?? false
                let relaunched = launch.map { old?.launch != $0 } ?? false
                let explicitResume = launch.map { date in
                    (host?.resumedLaunch?.timeIntervalSince1970 ?? planned?.resumedLaunch).map { abs($0 - date.timeIntervalSince1970) < 0.01 } ?? false
                } ?? false
                let openedForSetup = launch.map { date in
                    old?.openedForSetup(launch: date, observedSetupLaunch: setupLaunches[app]) ?? (setupLaunches[app] == date)
                } ?? false
                let outstandingDrafts = app == .outlook && !monitorIsNewer && session?.outstandingOutlook?.isEmpty == false
                let decision = monitorRecoveryDecision(boot: boot, launch: launch, prior: old, planned: host,
                                                       hasInterruptedQuit: staged != nil, hasOutstandingDrafts: outstandingDrafts,
                                                       openedForSetup: openedForSetup, explicitlyResumed: explicitResume)
                if decision == .hold { continue }
                if decision == .restorePrepared, let host, let process, let launch {
                    // Persist before sending a command. A monitor restart during a
                    // partial restore must not repeat the same plan in this host launch.
                    try await coordinator.updatePendingHost(app, generation: host.generation, root: sessionsRoot) {
                        $0.automaticAttemptedLaunch = launch
                    }
                    // Stamp the recipient before the shared replay so a partially
                    // opened host cannot also run the older monitor checkpoint.
                    let recipient = History(boot: boot, launch: launch, windows: app == .outlook ? [] : host.windows,
                                            running: true, outlook: old?.outlook,
                                            capturedAt: app == .outlook ? old?.capturedAt : host.capturedAt,
                                            displayLayouts: old?.displayLayouts)
                    try checkpoint.publish(encoder.encode(recipient), confirmed: false)
                    let started = ContinuousClock.now
                    let metrics = supportLog.map { _ in RecoveryMetrics() }
                    do {
                        let (restoredLaunch, skipped) = try await coordinator.recover {
                            try await beginPreparedHostRecovery(app, entry: host.positioned(using: old, on: topology),
                                                                process: process, root: sessionsRoot, metrics: metrics)
                        }
                        try await coordinator.updatePendingHost(app, generation: host.generation, root: sessionsRoot) {
                            $0.resumedLaunch = restoredLaunch
                            $0.skippedItems = skipped > 0 ? skipped : nil
                            $0.quitIncomplete = nil
                        }
                        let timing = metrics?.snapshot
                        let layout = timing?.windows.flatMap { $0.layoutIncomplete ? Failure($0.layoutIssue) : nil }
                        let error: (any Error)? = skipped > 0 ? RecoveryItemsSkipped(count: skipped) : layout
                        await supportLog?.record(.monitoring, .restore, error == nil ? .succeeded : .failed,
                                                 app: app, error: error, started: started, recovery: timing)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        await supportLog?.record(.monitoring, .restore, .failed, app: app, error: error, started: started, recovery: metrics?.snapshot)
                        throw error
                    }
                    emptySince = nil
                    if app == .outlook { outlookCache = nil }
                    continue
                }
                if decision == .restoreMonitored, let prior = old {
                    cleanedCoverage = nil
                    let recoveryFile = directory.appendingPathComponent(app.rawValue + "-before-restore.json")
                    let state = Snapshot(version: 1, captured: Date(), apps: [app.rawValue: prior.windows], failures: [:])
                    let checkpoint = try prior.outlook ?? encoder.encode(state)
                    try persist(checkpoint, to: recoveryFile)
                    let started = ContinuousClock.now
                    let metrics = supportLog.map { _ in RecoveryMetrics() }
                    do {
                        try await coordinator.recover {
                            if app == .outlook, prior.outlook != nil, let replayOutlook {
                                return .foreground { try await replayOutlook(recoveryFile) }
                            }
                            if let restoreCheckpoint {
                                try await restoreCheckpoint(state)
                                return .finished(())
                            }
                            return try await beginMonitoredRecovery(app, history: prior, outlookFile: recoveryFile, metrics: metrics)
                        }
                        try Task.checkCancellation()
                        let timing = metrics?.snapshot
                        let layout = timing?.windows.flatMap { $0.layoutIncomplete ? Failure($0.layoutIssue) : nil }
                        await supportLog?.record(.monitoring, .restore, layout == nil ? .succeeded : .failed,
                                                 app: app, error: layout, started: started, recovery: timing)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        print("\(app): previous checkpoint retained (\(error.localizedDescription))")
                        await supportLog?.record(.monitoring, .restore, .failed, app: app, error: error, started: started, recovery: metrics?.snapshot)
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
                    emptySince = nil
                    if app == .outlook { outlookCache = nil }
                    continue
                }
                guard let process, let launch else {
                    emptySince = nil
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
                var topologyUnchanged = true
                switch app {
                case .outlook:
                    entries = []
                    let captured = try await captureMonitoredOutlook(windows: currentWindows, openedForSetup: openedForSetup) {
                        await events.update(app, windows: $0)
                    } capture: {
                        try await captureAutomaticOutlook(process, file: file, views: currentWindows, cache: outlookCache,
                                                          requireAllViews: checkpoint.damaged)
                    }
                    outlook = captured.data
                    outlookCache = captured.cache
                default:
                    let capture = await captureEditorWindows(app, views: currentWindows, process: process)
                    captureIncomplete = capture.incomplete
                    let previous = old?.launch == launch ? old?.windows ?? [] : []
                    entries = capture.reconciling(with: previous).filter { !isPrivateRecoveryFile($0.file) }
                    // Read editor document identities before registering layout notifications.
                    topologyUnchanged = await MainActor.run {
                        events.update(app, windows: currentWindows)
                        return events.displayTopology == topology
                    }
                }
                try Task.checkCancellation()
                var latest = History(boot: boot, launch: launch, windows: entries, running: true, outlook: outlook,
                                     capturedAt: old?.capturedAt, displayLayouts: old?.displayLayouts)
                let confirmed = !captureIncomplete && !openedForSetup && !process.isTerminated && latest.hasRecovery
                if confirmed, app != .outlook, topologyUnchanged, let topology {
                    var layouts = latest.displayLayouts ?? EditorDisplayLayouts()
                    layouts.capture(entries, on: topology)
                    latest.displayLayouts = layouts
                }
                // Opening an editor only to review permission must not replay or clear its prior files.
                if openedForSetup, !latest.hasRecovery, let prior = old, prior.hasRecovery {
                    let held = prior.holdingSetupLaunch(boot: boot, launch: launch)
                    let data = try encoder.encode(held)
                    if data != oldData { try data.write(to: file, options: .atomic) }
                    continue
                }
                if !latest.hasRecovery, old?.hasRecovery == true, !(explicitResume && (relaunched || newBoot)) {
                    // Office can drop its windows before its process exits.
                    if emptySince == nil {
                        emptySince = Date()
                        await MainActor.run { events.confirmEmptyLater(app) }
                    }
                    if Date().timeIntervalSince(emptySince!) < 20 { continue }
                } else { emptySince = nil }
                if try encoder.encode(latest) != oldData || (latest.capturedAt == nil && latest.hasRecovery && !captureIncomplete && !openedForSetup) {
                    if !captureIncomplete && !openedForSetup { latest.capturedAt = Date() }
                    let coverage = confirmed && app != .outlook ? namedWindowCoverage(entries) : [:]
                    let shouldClean = !coverage.isEmpty && coverage != cleanedCoverage
                    let retired: [URL]
                    if shouldClean, let capturedAt = latest.capturedAt {
                        retired = supersededMonitorArchives(for: app, in: directory, capturedAt: capturedAt, coverage: coverage)
                    } else { retired = [] }
                    try checkpoint.publish(encoder.encode(latest), confirmed: confirmed, durable: !retired.isEmpty)
                    var cleanupSucceeded = true
                    for archive in retired where unlink(archive.path) != 0 && errno != ENOENT { cleanupSucceeded = false }
                    if shouldClean, cleanupSucceeded { cleanedCoverage = coverage }
                }
                if !openedForSetup, !currentWindows.isEmpty, timedCapture != launch {
                    timedCapture = launch
                    await supportLog?.record(.monitoring, .capture, captureIncomplete ? .failed : .succeeded,
                                             app: app, started: captureStarted)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch { print("\(app): retained previous checkpoint (\(error.localizedDescription))") }
        }
    }
}
