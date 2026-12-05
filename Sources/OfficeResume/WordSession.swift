import AppKit
import Carbon
import Darwin

let wordSessionRoot = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Office Resume/Word", isDirectory: true)

final class WordCommandLock {
    private let fd: Int32

    init?(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let handle = Darwin.open(directory.appendingPathComponent("command.lock").path,
                                 O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard handle >= 0 else { throw Failure("Cannot open the Word command lock") }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(handle)
            if code == EWOULDBLOCK { return nil }
            throw Failure("Cannot lock the Word session")
        }
        fd = handle
    }

    deinit { close(fd) }
}

struct WordMonitorState: Decodable {
    let pending: Bool
    let resumedLaunch: Double?
}

func wordMonitorState(_ root: URL) throws -> WordMonitorState? {
    let state = root.appendingPathComponent("state.json")
    do { return try JSONDecoder().decode(WordMonitorState.self, from: Data(contentsOf: state)) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
}

private func storeCommand(_ operation: String, _ id: String, _ payload: String, root: URL,
                          host: NSRunningApplication? = nil) throws -> String {
    guard let script = Bundle.module.url(forResource: "word_store", withExtension: "py") else {
        throw Failure("Missing Word session store")
    }
    let file = root.appendingPathComponent("message-" + UUID().uuidString)
    try Data(payload.utf8).write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [script.path, operation, id, file.path]
    var env = ProcessInfo.processInfo.environment
    env["OFFICE_RESUME_WORD_ROOT"] = root.path
    env["OFFICE_RESUME_WORD_OWNER"] = String(getpid())
    if let host {
        guard let launch = host.launchDate else { throw Failure("Cannot identify the Word process launch") }
        env["OFFICE_RESUME_WORD_HOST_PID"] = String(host.processIdentifier)
        env["OFFICE_RESUME_WORD_HOST_LAUNCH"] = String(launch.timeIntervalSince1970)
    }
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    process.environment = env
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else { throw Failure(message) }
    return message
}

func wordOnlyGuard() throws {
    let unsupported = Office.allCases.filter { $0 != .word && $0.running != nil }
    guard unsupported.isEmpty else {
        throw Failure("Session left open. Missing planned-quit adapters for " +
                      unsupported.map { String(describing: $0) }.joined(separator: ", "))
    }
}

func setupWord() async throws {
    let application: NSRunningApplication
    if let running = Office.word.running {
        application = running
    } else {
        guard try wordMonitorState(wordSessionRoot)?.pending != true else {
            throw Failure("A planned session awaits Resume Office. Open Word during setup before capturing a session.")
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Office.word.rawValue) else {
            throw Failure("Microsoft Word is not installed")
        }
        application = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
    let target = NSAppleEventDescriptor(processIdentifier: application.processIdentifier)
    let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true)
    let option = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    let trusted = AXIsProcessTrustedWithOptions([option: true] as CFDictionary)
    guard status == noErr else {
        throw Failure("Word Automation permission is required (OSStatus \(status)). Open Privacy & Security → Automation, then run setup-word again.")
    }
    guard trusted else {
        throw Failure("Enable the requesting app in Privacy & Security → Accessibility, then run setup-word again.")
    }
    print("Word Automation and Accessibility access are available.")
}

private func runCaptureMacro(_ app: NSRunningApplication) throws {
    let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
    guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else {
        throw Failure("Grant Automation access to Microsoft Word during setup")
    }
    // Address this process, so a closed Word instance cannot be relaunched by a late event.
    let event = NSAppleEventDescriptor(eventClass: 0x73575244, eventID: 0x31313439,
                                       targetDescriptor: target, returnID: -1, transactionID: 0)
    event.setParam(NSAppleEventDescriptor(string: "OfficeResumeCapture.OfficeResumeCaptureSession"),
                   forKeyword: 0x35313132)
    let result = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 180)
    if let code = result.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, code != 0 {
        throw Failure("Word capture macro unavailable (\(code)). Check the installed Word template and macro permission.")
    }
}

func wordCommand(_ command: String) async throws {
    if command == "quit-office" { try wordOnlyGuard() }
    guard let lock = try WordCommandLock(wordSessionRoot) else { throw Failure("Another Word session command is running") }
    defer { withExtendedLifetime(lock) {} }
    if command == "resume-office" {
        let names = ["restore-owner", "restore-token", "restore-request.txt", "restore-result.txt"]
        let transient = names.map { wordSessionRoot.appendingPathComponent($0) }
        for file in transient where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        defer { for file in transient { try? FileManager.default.removeItem(at: file) } }
        try Data(String(getpid()).utf8).write(to: transient[0], options: .atomic)
        try Data(UUID().uuidString.lowercased().utf8).write(to: transient[1], options: .atomic)
        try await resumeWordSession(root: wordSessionRoot)
        return
    }

    guard let process = Office.word.running else { throw Failure("Word is closed") }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: Office.word.rawValue).count == 1,
          AXIsProcessTrusted() else { throw Failure("A single accessible Word process is required") }
    let inventory = try windows(process)
    guard !inventory.isEmpty else { throw Failure("Word has no accessible document windows") }
    for item in inventory {
        let title = attribute(item, kAXTitleAttribute) as? String ?? "unknown window"
        let children = attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        let hasSheet = children.contains { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
        guard attribute(item, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attribute(item, kAXModalAttribute) as? Bool != true,
              !hasSheet else {
            throw Failure("Unresolved Word window: " + title)
        }
    }
    let probe = command == "probe-word-capture"
    let mode = probe ? "probe" : "quit"
    let id = UUID().uuidString.lowercased()
    _ = try storeCommand("prepare", id, mode, root: wordSessionRoot, host: process)
    let caller = wordSessionRoot.appendingPathComponent("caller")
    let windowCount = wordSessionRoot.appendingPathComponent("windows")
    defer {
        try? FileManager.default.removeItem(at: windowCount)
        try? FileManager.default.removeItem(at: caller)
        _ = try? storeCommand("cancel", id, "", root: wordSessionRoot)
    }
    try Data(String(inventory.count).utf8).write(to: windowCount, options: .atomic)
    try Data(id.utf8).write(to: caller, options: .atomic)
    var eventError: Error?
    do { try runCaptureMacro(process) } catch { eventError = error }
    let errorFile = wordSessionRoot.appendingPathComponent("requests/\(id)/error.txt")
    if let details = try? String(contentsOf: errorFile, encoding: .utf8) { throw Failure(details) }
    if probe {
        let result = wordSessionRoot.appendingPathComponent("probes/\(id)")
        guard FileManager.default.fileExists(atPath: result.appendingPathComponent("manifest.json").path) else {
            throw eventError ?? Failure("Word did not acknowledge the request. Verify the template and AppleScriptTask bridge installation.")
        }
        print("Word capture probe: \(result.path)")
    } else {
        // Word can exit before it replies. Only the durable generation and process exit establish success.
        let stateURL = wordSessionRoot.appendingPathComponent("state.json")
        let info = (try? Data(contentsOf: stateURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard info?["generation"] as? String == id, info?["pending"] as? Bool == true else {
            throw eventError ?? Failure("Word did not publish a complete session. Verify the template and bridge installation.")
        }
        for _ in 0..<50 where !process.isTerminated { try await Task.sleep(nanoseconds: 100_000_000) }
        guard process.isTerminated else { throw Failure("Checkpoint \(id) is complete. Word is still running.") }
        print("Word quit. Session \(id) awaits Resume Office.")
    }
}
