import AppKit
import Darwin

private struct History: Codable {
    let boot: String
    let launch: Date
    let windows: [Window]
    var running: Bool
}

private func bootID() throws -> String {
    var bytes = [CChar](repeating: 0, count: 128)
    var size = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else {
        throw Failure("Cannot identify this macOS boot session")
    }
    return String(cString: bytes)
}

// Only identified local files can be resumed unattended. Other content stays in its own recovery adapter.
func watch(_ directory: URL, wordRoot: URL = wordSessionRoot) async throws {
    guard AXIsProcessTrusted() else { throw Failure("Accessibility access is required for monitoring") }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let lock = open(directory.appendingPathComponent("monitor.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lock >= 0 else { throw Failure("Cannot lock the monitor directory") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure("Monitor already running") }
    let boot = try bootID()
    var emptySince: [Office: Date] = [:]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    while !Task.isCancelled {
        for app in Office.allCases where app != .outlook {
            let file = directory.appendingPathComponent(app.rawValue + ".json")
            do {
                let commandLock = app == .word ? try WordCommandLock(wordRoot) : nil
                defer { withExtendedLifetime(commandLock) {} }
                if app == .word && commandLock == nil { continue }
                let planned = app == .word ? try wordMonitorState(wordRoot) : nil
                if planned?.pending == true { continue }
                let oldData = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
                let old = try oldData.map { try JSONDecoder().decode(History.self, from: $0) }
                let process = app.running
                let newBoot = old.map { $0.boot != boot } ?? false
                let relaunched = process?.launchDate.map { old?.launch != $0 } ?? false
                let explicitResume = process?.launchDate.map { date in
                    planned?.resumedLaunch.map { abs($0 - date.timeIntervalSince1970) < 0.01 } ?? false
                } ?? false
                if let prior = old, !prior.windows.isEmpty, !explicitResume,
                   (newBoot && prior.running || process != nil && relaunched) {
                    let state = Snapshot(version: 1, captured: Date(), apps: [app.rawValue: prior.windows], failures: [:])
                    // Retain the pre-restore state, including files on temporarily missing volumes.
                    try encoder.encode(state).write(to: directory.appendingPathComponent(app.rawValue + "-before-restore.json"),
                                                    options: .atomic)
                    do { try await restore(state) }
                    catch { print("\(app): \(error.localizedDescription). Previous checkpoint retained.") }
                    guard let launch = app.running?.launchDate else {
                        let suspended = History(boot: boot, launch: prior.launch, windows: prior.windows, running: false)
                        try encoder.encode(suspended).write(to: file, options: .atomic)
                        continue
                    }
                    let resumed = History(boot: boot, launch: launch, windows: prior.windows, running: true)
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
                let entries = try windows(process).map(record).filter { $0.file != nil }
                if entries.isEmpty, old?.windows.isEmpty == false, !(explicitResume && (relaunched || newBoot)) {
                    // Office can drop its windows before its process exits.
                    if emptySince[app] == nil { emptySince[app] = Date() }
                    if Date().timeIntervalSince(emptySince[app]!) < 20 { continue }
                } else { emptySince[app] = nil }
                let latest = History(boot: boot, launch: launch, windows: entries, running: true)
                let data = try encoder.encode(latest)
                if data != oldData { try data.write(to: file, options: .atomic) }
            } catch { print("\(app): retained previous checkpoint (\(error.localizedDescription))") }
        }
        try await Task.sleep(nanoseconds: 5_000_000_000)
    }
}
