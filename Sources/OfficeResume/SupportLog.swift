import Foundation

enum SupportOperation: String, Codable, Sendable {
    case app, accessibility, login, monitoring, quitOffice, resumeOffice, access, update
}

enum SupportStage: String, Codable, Sendable {
    case start, finish, permission, prepare, checkpoint, close, restore, refresh, signIn, check, install
}

enum SupportOutcome: String, Codable, Sendable {
    case started, succeeded, failed, granted, denied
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
    private let clock: @Sendable () -> Date
    private var nextExpiry = Date.distantPast

    init(directory: URL = officeSupportDirectory.appendingPathComponent("Diagnostics", isDirectory: true),
         clock: @escaping @Sendable () -> Date = { Date() }) {
        file = directory.appendingPathComponent("events.json")
        self.clock = clock
    }

    func record(_ operation: SupportOperation, _ stage: SupportStage, _ outcome: SupportOutcome,
                app: Office? = nil, error: (any Error)? = nil, started: ContinuousClock.Instant? = nil) {
        let now = clock()
        let elapsed = started.map { start in
            let duration = start.duration(to: .now).components
            return min(Int(Self.retention * 1000), Int(duration.seconds) * 1000 + Int(duration.attoseconds / 1_000_000_000_000_000))
        }
        do {
            var recent = Self.recent(try read(), at: now)
            recent.append(Entry(date: now, operation: operation, stage: stage, outcome: outcome,
                                app: app, error: error.map(ErrorCode.init), elapsedMilliseconds: elapsed))
            try write(Array(recent.suffix(Self.maximumEvents)))
        } catch {
            // A support log must never prevent an Office operation.
        }
    }

    func prune() {
        let now = clock()
        guard nextExpiry <= now else { return }
        _ = pruned(at: now)
    }

    func report(appVersion: String?, appBuild: String?, macOS: OperatingSystemVersion,
                officeVersions: [Office: String]) -> String {
        let now = clock()
        let entries = pruned(at: now)
        var lines = [
            "Office Resume diagnostic report (format 1)",
            "App \(Self.version(appVersion)) (build \(Self.version(appBuild)))",
            "macOS \(macOS.majorVersion).\(macOS.minorVersion).\(macOS.patchVersion)",
        ]
        for app in Office.allCases {
            if let version = officeVersions[app] { lines.append("\(Self.name(app)) \(Self.version(version))") }
        }
        lines.append("")
        if entries.isEmpty { lines.append("No diagnostic events in the last 24 hours.") }
        for entry in entries {
            let age = Int(now.timeIntervalSince(entry.date))
            var fields = ["\(age)s ago", entry.operation.rawValue, entry.stage.rawValue, entry.outcome.rawValue]
            if let app = entry.app { fields.append(Self.name(app)) }
            if let failure = entry.error {
                fields.append(failure.kind.rawValue)
                if let code = failure.code, (-32_768...32_767).contains(code) { fields.append("code=\(code)") }
            }
            if let duration = entry.elapsedMilliseconds, (0...Int(Self.retention * 1000)).contains(duration) {
                fields.append("\(duration)ms")
            }
            lines.append(fields.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }

    private func pruned(at now: Date) -> [Entry] {
        do {
            let all = try read()
            let recent = Self.recent(all, at: now)
            if recent.count != all.count { try? write(recent) }
            else { nextExpiry = recent.first?.date.addingTimeInterval(Self.retention) ?? .distantFuture }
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
            let values = try path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= Self.maximumBytes else { return [] }
            let reader = try FileHandle(forReadingFrom: path)
            defer { try? reader.close() }
            guard let data = try reader.read(upToCount: Self.maximumBytes + 1), data.count <= Self.maximumBytes else { return [] }
            return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func write(_ entries: [Entry]) throws {
        let path = try profileDestination(file.path)
        let files = FileManager.default
        if entries.isEmpty {
            if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
        } else {
            let directory = path.deletingLastPathComponent()
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let data = try JSONEncoder().encode(entries)
            guard data.count <= Self.maximumBytes else { return }
            try data.write(to: path, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }
        nextExpiry = entries.first?.date.addingTimeInterval(Self.retention) ?? .distantFuture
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
