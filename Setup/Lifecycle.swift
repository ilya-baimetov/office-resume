import AppKit
import CoreServices
import Darwin

struct SetupError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Lifecycle {
    let home: URL
    let payload: URL
    let id: String
    let folder: String
    private let fm = FileManager.default
    var root: URL { home.appendingPathComponent(folder, isDirectory: true) }
    var applications: URL { home.appendingPathComponent("Applications", isDirectory: true) }
    var app: URL { applications.appendingPathComponent("Office Resume.app", isDirectory: true) }
    var legacyApp: URL { root.appendingPathComponent("Office Resume.app", isDirectory: true) }

    var hasInstallation: Bool {
        [app, legacyApp].contains { fm.fileExists(atPath: $0.path) }
    }

    private func installedBundles() throws -> [URL] {
        try rejectLink(applications)
        return try [app, legacyApp].filter { url in
            try rejectLink(url)
            guard fm.fileExists(atPath: url.path) else { return false }
            guard Bundle(url: url)?.bundleIdentifier == id else { throw SetupError("Unexpected application at \(url.path).") }
            return true
        }
    }

    @discardableResult
    func run(_ path: String, _ arguments: [String], environment: [String: String]? = nil) throws -> String {
        let p = Process(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        p.environment = environment
        p.standardOutput = output
        p.standardError = output
        try p.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw SetupError("\(URL(fileURLWithPath: path).lastPathComponent) failed. \(message)")
        }
        return message
    }

    func checkBundle(_ url: URL) throws {
        guard Bundle(url: url)?.bundleIdentifier == id else { throw SetupError("Unexpected application at \(url.path).") }
        try run("/usr/bin/codesign", ["--verify", "--strict", url.path])
    }

    private func rejectLink(_ url: URL) throws {
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw SetupError("Setup cannot use the symbolic link at \(url.path).")
        }
    }

    private func lockRoot() throws -> Int32 {
        try rejectLink(root)
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SetupError("Cannot open the Office Resume folder.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SetupError("Another setup operation is in progress.")
        }
        return fd
    }

    // The original alpha has no termination delegate. Its on-disk locks cover
    // a save/restore in progress; newer releases also decline quit while busy.
    private func lockCommands() throws -> [Int32] {
        var locks: [Int32] = []
        do {
            for dir in ["Sessions", "Word"] {
                let parent = root.appendingPathComponent(dir)
                try rejectLink(parent)
                let lock = open(parent.appendingPathComponent("command.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                if lock < 0 && errno == ENOENT { continue }
                guard lock >= 0 else { throw SetupError("Cannot inspect the current Office operation.") }
                locks.append(lock)
                guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw SetupError("Office Resume is saving or restoring a session. Try again when it finishes.") }
            }
            return locks
        } catch {
            for lock in locks { close(lock) }
            throw error
        }
    }

    private func stopApp() async throws {
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        for process in processes {
            guard [app, legacyApp].contains(where: { $0.standardizedFileURL.path == process.bundleURL?.standardizedFileURL.path }) else {
                throw SetupError("Close the other running copy of Office Resume before continuing.")
            }
            process.terminate()
        }
        for _ in 0..<50 {
            if processes.allSatisfy({ process in
                process.isTerminated || (kill(process.processIdentifier, 0) == -1 && errno == ESRCH)
            }) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw SetupError("Office Resume is busy. Finish its current operation and try again.")
    }

    private func designated(_ url: URL) throws -> String {
        let output = try run("/usr/bin/codesign", ["-d", "-r-", url.path])
        guard let value = output.components(separatedBy: "designated => ").last?.trimmingCharacters(in: .whitespacesAndNewlines),
              output.contains("designated => "), !value.isEmpty else { throw SetupError("Cannot read the signing identity.") }
        return value
    }

    private func downloadID() -> UUID? {
        guard Bundle(url: payload)?.object(forInfoDictionaryKey: "OfficeResumeRequiresSubscription") as? Bool == true,
              let volume = try? payload.resourceValues(forKeys: [.volumeURLKey]).volume,
              let plist = try? run("/usr/bin/hdiutil", ["info", "-plist"]),
              let image = DownloadAttribution.diskImage(forVolume: volume, diskImages: Data(plist.utf8)) else { return nil }
        return DownloadAttribution.id(forDiskImage: image)
    }

    func install(reviewAutomation: Bool = false) async throws {
        try checkBundle(payload)
        func version(_ url: URL) throws -> Int {
            let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard let raw = info?["CFBundleVersion"] as? String,
                  let number = Int(raw) else { throw SetupError("Unrecognized application build number.") }
            return number
        }
        let nextBuild = try version(payload)
        let fd = try lockRoot()
        defer { close(fd) }
        let installed = try installedBundles()
        if !fm.fileExists(atPath: applications.path) {
            try fm.createDirectory(at: applications, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        for old in installed {
            try checkBundle(old)
            let previous = try designated(old)
            if !previous.hasPrefix("cdhash ") {
                try run("/usr/bin/codesign", ["--verify", "--strict", "--test-requirement", "=" + previous, payload.path])
            }
            if try nextBuild < version(old) { throw SetupError("A newer version is already installed.") }
        }
        let staging = applications.appendingPathComponent(".office-resume-setup-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let next = staging.appendingPathComponent("Office Resume.app", isDirectory: true)
        try fm.copyItem(at: payload, to: next)
        try checkBundle(next)
        let locks = try lockCommands()
        defer { for lock in locks { close(lock) } }
        try await stopApp()
        func swap() throws {
            guard renamex_np(next.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        let exists = installed.contains(app)
        if exists { try swap() } else { try fm.moveItem(at: next, to: app) }
        let downloadID = downloadID()
        let previousDownloadID = DownloadAttribution.installedID(in: root)
        let supersededUpdate = DownloadAttribution.update(forBuild: nextBuild, in: root)
        if let supersededUpdate { DownloadAttribution.clear(supersededUpdate, in: root) }
        if let downloadID { try? DownloadAttribution.save(downloadID, in: root) }
        do {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = reviewAutomation
            if reviewAutomation { cfg.environment = ["OFFICE_RESUME_REVIEW_AUTOMATION": "1"] }
            let launched = try await NSWorkspace.shared.openApplication(at: app, configuration: cfg)
            guard launched.bundleURL?.standardizedFileURL.path == app.standardizedFileURL.path else {
                throw SetupError("macOS launched Office Resume from another location.")
            }
        } catch {
            if let supersededUpdate { try? DownloadAttribution.save(supersededUpdate, in: root) }
            if let downloadID, DownloadAttribution.installedID(in: root) == downloadID {
                if let previousDownloadID { try? DownloadAttribution.save(previousDownloadID, in: root) }
                else { DownloadAttribution.clear(downloadID, in: root) }
            }
            if exists { try swap() } else { try fm.removeItem(at: app) }
            throw error
        }
        if installed.contains(legacyApp) { try fm.removeItem(at: legacyApp) }
        if let downloadID { await DownloadAttribution.reportInstallation(downloadID) }
    }

    func remove() async throws {
        try checkBundle(payload)
        let fd = try lockRoot()
        defer { close(fd) }
        let installed = try installedBundles()
        let locks = try lockCommands()
        defer { for lock in locks { close(lock) } }
        try await stopApp()

        // A temporary copy at the old location also permits scoped cleanup after a manual deletion.
        for target in installed.isEmpty ? [legacyApp] : installed {
            try clearRegistrations(at: target, exists: !installed.isEmpty)
        }

        // Cocoa may create these exact per-app locations outside the profile.
        let library = home.appendingPathComponent("Library", isDirectory: true)
        for path in ["Caches/" + id, "Preferences/" + id + ".plist", "Saved Application State/" + id + ".savedState",
                     "HTTPStorages/" + id, "HTTPStorages/" + id + ".binarycookies", "WebKit/" + id] {
            let url = library.appendingPathComponent(path)
            try rejectLink(url.deletingLastPathComponent())
            do { try fm.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
        if installed.contains(app) { try fm.removeItem(at: app) }
        try fm.removeItem(at: root)
    }

    private func clearRegistrations(at target: URL, exists: Bool) throws {
        // Run current cleanup code with the app's bundle identity at its installed path.
        // Older builds predate setup, and the user may already have trashed the app.
        let stage = target.deletingLastPathComponent().appendingPathComponent(".office-resume-remove-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let helper = stage.appendingPathComponent("Office Resume.app", isDirectory: true)
        try fm.copyItem(at: payload, to: helper)
        try checkBundle(helper)
        if exists {
            guard renamex_np(helper.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else { try fm.moveItem(at: helper, to: target) }
        do {
            guard LSRegisterURL(target as CFURL, true) == noErr else { throw SetupError("Cannot register the app for privacy cleanup.") }
            var env = ProcessInfo.processInfo.environment
            env["OFFICE_RESUME_REMOVE_LOGIN_ITEM"] = "1"
            try run(target.appendingPathComponent("Contents/MacOS/OfficeResume").path, [], environment: env)
            try run("/usr/bin/tccutil", ["reset", "All", id])
        } catch {
            if exists {
                if renamex_np(helper.path, target.path, UInt32(RENAME_SWAP)) != 0 {
                    // Keep the prior app outside the disposable stage for manual recovery.
                    try fm.moveItem(at: helper, to: root.appendingPathComponent("Office Resume Previous.app"))
                }
            } else { try fm.removeItem(at: target) }
            throw error
        }
    }
}
