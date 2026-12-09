import Foundation

enum SupportOperation: String, Codable, Sendable {
    case app, accessibility, login, monitoring, quitOffice, resumeOffice, access, update
}

enum SupportStage: String, Codable, Sendable {
    case start, finish, permission, capture, prepare, checkpoint, close, restore, refresh, signIn, check, install, relaunch
}

enum SupportOutcome: String, Codable, Sendable {
    case started, succeeded, failed, granted, denied
}

struct UpdateBuilds: Codable, Equatable, Sendable {
    let previous: Int
    let target: Int

    var isValid: Bool { previous > 0 && previous < target && target <= 9_999_999_999 }
    var text: String { "build \(previous) → \(target)" }
}

struct WindowRestoreCounts: Codable, Equatable, Sendable {
    var opened = 0
    var unopened = 0
    var recreated = 0
    var missing = 0
    var placed = 0
    var unplaced = 0

    var isValid: Bool { [opened, unopened, recreated, missing, placed, unplaced].allSatisfy { (0...100_000).contains($0) } }
    var layoutIncomplete: Bool { missing > 0 || unplaced > 0 }
    var layoutIssue: String {
        var details: [String] = []
        if missing > 0 { details.append("Windows not recreated: \(missing)") }
        if unplaced > 0 { details.append("Window placements not completed: \(unplaced)") }
        return details.joined(separator: "\n")
    }

    mutating func add(_ counts: Self) {
        opened = min(100_000, opened + counts.opened)
        unopened = min(100_000, unopened + counts.unopened)
        recreated = min(100_000, recreated + counts.recreated)
        missing = min(100_000, missing + counts.missing)
        placed = min(100_000, placed + counts.placed)
        unplaced = min(100_000, unplaced + counts.unplaced)
    }
}

struct RecoveryTiming: Codable, Equatable, Sendable {
    var dispatch = 0
    var confirmation = 0
    var layout = 0
    var retries = 0
    var windows: WindowRestoreCounts? = nil

    var isValid: Bool {
        [dispatch, confirmation, layout].allSatisfy { (0...86_400_000).contains($0) } &&
            (0...100_000).contains(retries) && windows?.isValid != false
    }

    var text: String {
        let phases = "dispatch \(dispatch)ms, confirmation \(confirmation)ms, layout \(layout)ms, retries \(retries)"
        guard let windows else { return phases }
        return phases + " · files opened \(windows.opened), unopened \(windows.unopened) · windows recreated \(windows.recreated), missing \(windows.missing), placed \(windows.placed), unplaced \(windows.unplaced)"
    }
}

// One instance belongs to one host's explicit or automatic replay. Nothing is
// written until the existing restore event is recorded.
final class RecoveryMetrics: @unchecked Sendable {
    private let lock = NSLock()
    private var timing = RecoveryTiming()
    private var measured = false

    func add(_ phase: WritableKeyPath<RecoveryTiming, Int>, since start: ContinuousClock.Instant) {
        let duration = start.duration(to: .now).components
        let milliseconds = Int(duration.seconds) * 1000 + Int(duration.attoseconds / 1_000_000_000_000_000)
        lock.withLock {
            timing[keyPath: phase] = min(86_400_000, timing[keyPath: phase] + milliseconds)
            measured = true
        }
    }

    func retried() {
        lock.withLock {
            timing.retries = min(100_000, timing.retries + 1)
            measured = true
        }
    }

    func addWindows(_ counts: WindowRestoreCounts) {
        lock.withLock {
            var windows = timing.windows ?? WindowRestoreCounts()
            windows.add(counts)
            timing.windows = windows
            measured = true
        }
    }

    var snapshot: RecoveryTiming? { lock.withLock { measured ? timing : nil } }
}

struct SupportReport: Encodable, Sendable {
    struct Event: Encodable, Sendable {
        let timestamp: String
        let operation: SupportOperation
        let stage: SupportStage
        let outcome: SupportOutcome
        let app: String?
        let errorKind: String?
        let errorCode: Int?
        let elapsedMilliseconds: Int?
        let updateBuilds: UpdateBuilds?
        let recovery: RecoveryTiming?

        var text: String {
            var fields = [timestamp, operation.rawValue, stage.rawValue, outcome.rawValue]
            if let app { fields.append(app) }
            if let errorKind { fields.append(errorKind) }
            if let errorCode { fields.append("code=\(errorCode)") }
            if let elapsedMilliseconds { fields.append("\(elapsedMilliseconds)ms") }
            if let updateBuilds { fields.append(updateBuilds.text) }
            if let recovery { fields.append(recovery.text) }
            return fields.joined(separator: " · ")
        }
    }

    let format = 2
    let appVersion: String
    let appBuild: String
    let macOS: String
    let officeVersions: [String: String]
    let events: [Event]

    var text: String {
        var lines = ["Office Resume diagnostic report (format \(format))", "App \(appVersion) (build \(appBuild))", "macOS \(macOS)"]
        for name in ["Word", "Excel", "PowerPoint", "Outlook"] {
            if let version = officeVersions[name] { lines.append("\(name) \(version)") }
        }
        lines.append("")
        lines += events.isEmpty ? ["No diagnostic events in the last 24 hours."] : events.map(\.text)
        return lines.joined(separator: "\n")
    }
}

actor SupportLog {
    static let retention: TimeInterval = 24 * 60 * 60
    static let maximumEvents = 256
    private static let maximumBytes = 64 * 1024

    // The only retained fields are enums, a timestamp and bounded numeric metadata.
    private struct Entry: Codable {
        let date: Date
        let operation: SupportOperation
        let stage: SupportStage
        let outcome: SupportOutcome
        let app: Office?
        let error: ErrorCode?
        let elapsedMilliseconds: Int?
        var updateBuilds: UpdateBuilds? = nil
        var updateID: UUID? = nil
        var recovery: RecoveryTiming? = nil
    }

    private struct PendingUpdate: Codable {
        let id: UUID
        let builds: UpdateBuilds
        let started: Date
    }

    private struct ErrorCode: Codable {
        enum Kind: String, Codable { case cocoa, posix, network, system, office, other }
        let kind: Kind
        let code: Int?

        init(_ error: any Error) {
            let underlying = error as NSError
            switch underlying.domain {
            case NSCocoaErrorDomain: kind = .cocoa
            case NSPOSIXErrorDomain: kind = .posix
            case NSURLErrorDomain: kind = .network
            case NSOSStatusErrorDomain: kind = .system
            default: kind = error is Failure ? .office : .other
            }
            code = kind != .office && kind != .other && (-32_768...32_767).contains(underlying.code)
                ? underlying.code : nil
        }
    }

    private let file: URL
    private let pendingUpdate: URL
    private let clock: @Sendable () -> Date
    private var expiry: Date?
    private var expiryTask: Task<Void, Never>?

    init(directory: URL = officeSupportDirectory.appendingPathComponent("Diagnostics", isDirectory: true),
         clock: @escaping @Sendable () -> Date = { Date() }) {
        file = directory.appendingPathComponent("events.json")
        pendingUpdate = directory.appendingPathComponent("pending-update.json")
        self.clock = clock
    }

    deinit { expiryTask?.cancel() }

    func record(_ operation: SupportOperation, _ stage: SupportStage, _ outcome: SupportOutcome,
                app: Office? = nil, error: (any Error)? = nil, started: ContinuousClock.Instant? = nil,
                updateBuilds: UpdateBuilds? = nil, recovery: RecoveryTiming? = nil) {
        let now = clock()
        let elapsed = started.map { start in
            let duration = start.duration(to: .now).components
            return min(Int(Self.retention * 1000), Int(duration.seconds) * 1000 + Int(duration.attoseconds / 1_000_000_000_000_000))
        }
        let timing = stage == .restore && app != nil && (operation == .monitoring || operation == .resumeOffice) &&
            (outcome == .succeeded || outcome == .failed)
            ? recovery.flatMap { $0.isValid ? $0 : nil } : nil
        _ = try? append(Entry(date: now, operation: operation, stage: stage, outcome: outcome,
                              app: app, error: error.map(ErrorCode.init), elapsedMilliseconds: elapsed,
                              updateBuilds: updateBuilds, recovery: timing))
    }

    // Sparkle can terminate the app as soon as this delegate callback returns.
    nonisolated func expectRelaunch(_ builds: UpdateBuilds) {
        guard builds.isValid else { return }
        let receipt = PendingUpdate(id: UUID(), builds: builds, started: clock())
        try? Self.writePrivate(JSONEncoder().encode(receipt), to: pendingUpdate)
    }

    func recordRelaunch(runningBuild: Int) -> Bool {
        guard let receipt = readPendingUpdate() else { return false }
        let now = clock()
        guard receipt.started <= now, receipt.started.addingTimeInterval(Self.retention) > now else {
            clearPendingUpdate(receipt)
            return false
        }
        let outcome: SupportOutcome = runningBuild == receipt.builds.target ? .succeeded : .failed
        let recorded = finishUpdate(receipt, stage: .relaunch, outcome: outcome, error: nil)
        return recorded && outcome == .succeeded
    }

    func recordInstallFailure(_ builds: UpdateBuilds, error: any Error) {
        if let receipt = readPendingUpdate(), receipt.builds == builds {
            finishUpdate(receipt, stage: .install, outcome: .failed, error: error)
        } else {
            record(.update, .install, .failed, error: error, updateBuilds: builds)
        }
    }

    @discardableResult
    private func finishUpdate(_ receipt: PendingUpdate, stage: SupportStage, outcome: SupportOutcome, error: (any Error)?) -> Bool {
        do {
            let recorded = try append(Entry(date: clock(), operation: .update, stage: stage, outcome: outcome, app: nil,
                                            error: error.map(ErrorCode.init), elapsedMilliseconds: nil,
                                            updateBuilds: receipt.builds, updateID: receipt.id))
            clearPendingUpdate(receipt)
            return recorded
        } catch {
            // Keep the receipt so a later launch can record the update result.
            return false
        }
    }

    private func readPendingUpdate() -> PendingUpdate? {
        guard let path = try? profileDestination(pendingUpdate.path),
              let data = try? Self.readPrivate(from: path, maximumBytes: 512),
              let receipt = try? JSONDecoder().decode(PendingUpdate.self, from: data), receipt.builds.isValid else { return nil }
        return receipt
    }

    private func clearPendingUpdate(_ receipt: PendingUpdate) {
        guard readPendingUpdate()?.id == receipt.id, let path = try? profileDestination(pendingUpdate.path) else { return }
        try? FileManager.default.removeItem(at: path)
    }

    @discardableResult
    private func append(_ entry: Entry) throws -> Bool {
        var recent = Self.recent(try read(), at: entry.date)
        if let id = entry.updateID, recent.contains(where: { $0.updateID == id }) { return false }
        recent.append(entry)
        try write(Array(recent.suffix(Self.maximumEvents)))
        return true
    }

    private func scheduleExpiry(for entries: [Entry]) {
        let deadline = entries.first?.date.addingTimeInterval(Self.retention)
        guard deadline != expiry else { return }
        expiryTask?.cancel()
        expiry = deadline
        guard let deadline else { return }
        let delay = max(0, deadline.timeIntervalSince(clock()))
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            await self?.expire(deadline)
        }
    }

    private func expire(_ deadline: Date) {
        guard expiry == deadline else { return }
        expiry = nil
        _ = pruned(at: clock())
    }

    func prune() {
        let now = clock()
        guard expiry.map({ $0 <= now }) ?? true else { return }
        _ = pruned(at: now)
    }

    func report(appVersion: String?, appBuild: String?, macOS: OperatingSystemVersion,
                officeVersions: [Office: String]) -> SupportReport {
        let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
        let versions = Dictionary(uniqueKeysWithValues: officeVersions.map { (Self.name($0.key), Self.version($0.value)) })
        let events = pruned(at: clock()).map { entry in
            SupportReport.Event(timestamp: entry.date.formatted(timestamp), operation: entry.operation, stage: entry.stage,
                outcome: entry.outcome, app: entry.app.map(Self.name), errorKind: entry.error?.kind.rawValue,
                errorCode: entry.error?.code.flatMap { (-32_768...32_767).contains($0) ? $0 : nil },
                elapsedMilliseconds: entry.elapsedMilliseconds.flatMap { (0...Int(Self.retention * 1000)).contains($0) ? $0 : nil },
                updateBuilds: entry.updateBuilds.flatMap { $0.isValid ? $0 : nil },
                recovery: entry.recovery.flatMap { $0.isValid ? $0 : nil })
        }
        return SupportReport(appVersion: Self.version(appVersion), appBuild: Self.version(appBuild),
            macOS: "\(macOS.majorVersion).\(macOS.minorVersion).\(macOS.patchVersion)", officeVersions: versions, events: events)
    }

    private func pruned(at now: Date) -> [Entry] {
        do {
            let all = try read()
            let recent = Self.recent(all, at: now)
            if recent.count != all.count { try? write(recent) }
            else { scheduleExpiry(for: recent) }
            return recent
        } catch { return [] }
    }

    private static func recent(_ entries: [Entry], at now: Date) -> [Entry] {
        let cutoff = now.addingTimeInterval(-retention)
        return Array(entries.filter { $0.date > cutoff && $0.date <= now }.sorted { $0.date < $1.date }.suffix(maximumEvents))
    }

    private func read() throws -> [Entry] {
        let path = try profileDestination(file.path)
        do {
            guard let data = try Self.readPrivate(from: path, maximumBytes: Self.maximumBytes) else { return [] }
            return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private static func readPrivate(from path: URL, maximumBytes: Int) throws -> Data? {
        let values = try path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= maximumBytes else { return nil }
        let reader = try FileHandle(forReadingFrom: path)
        defer { try? reader.close() }
        guard let data = try reader.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        return data
    }

    private static func writePrivate(_ data: Data, to file: URL) throws {
        let path = try profileDestination(file.path)
        let files = FileManager.default
        let directory = path.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: path, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    private func write(_ entries: [Entry]) throws {
        let path = try profileDestination(file.path)
        let files = FileManager.default
        if entries.isEmpty {
            if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
        } else {
            // Leave room for UTC timestamps and the report envelope on upload.
            let budget = Self.maximumBytes - 8 * 1024
            let encoder = JSONEncoder()
            var retained = entries[...]
            var data = try encoder.encode(entries)
            while data.count > budget, retained.count > 1 {
                let discard = max(1, retained.count * (data.count - budget) / data.count)
                retained = retained.dropFirst(discard)
                data = try encoder.encode(Array(retained))
            }
            guard data.count <= budget else { throw CocoaError(.fileWriteOutOfSpace) }
            try Self.writePrivate(data, to: path)
            scheduleExpiry(for: Array(retained))
            return
        }
        scheduleExpiry(for: entries)
    }

    private static func version(_ value: String?) -> String {
        guard let value, !value.isEmpty, value.utf8.count <= 24,
              value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return "unknown" }
        return value
    }

    private static func name(_ app: Office) -> String {
        switch app {
        case .word: "Word"
        case .excel: "Excel"
        case .powerpoint: "PowerPoint"
        case .outlook: "Outlook"
        }
    }
}
