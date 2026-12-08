import AppKit
import Carbon
import Darwin

let officeSupportDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".OfficeResume", isDirectory: true)
let wordSessionRoot = officeSupportDirectory.appendingPathComponent("Word", isDirectory: true)

// Internal checkpoints and recovery outputs stay inside the user's profile.
func profileDestination(_ path: String) throws -> URL {
    let root = officeSupportDirectory.standardizedFileURL
    let url = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
    guard url.path.hasPrefix(root.path + "/") else {
        throw Failure("Choose a location inside ~/.OfficeResume.")
    }
    // Reject symlinks before creating anything, including a dangling link at the destination.
    var component = url
    while component.path != root.deletingLastPathComponent().path {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: component.path)) != nil {
            throw Failure("A symbolic link redirects this profile path.")
        }
        component.deleteLastPathComponent()
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

func officeTemporaryDirectory() throws -> URL {
    let directory = officeSupportDirectory.appendingPathComponent("Temp", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
    return directory
}

final class WordCommandLock {
    private let fd: Int32

    init?(_ directory: URL, shared: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let handle = Darwin.open(directory.appendingPathComponent("command.lock").path,
                                 O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard handle >= 0 else { throw Failure("Cannot open the Word command lock") }
        guard flock(handle, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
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
    let skippedCount: Int?
}

func wordMonitorState(_ root: URL) throws -> WordMonitorState? {
    let state = root.appendingPathComponent("state.json")
    do { return try JSONDecoder().decode(WordMonitorState.self, from: Data(contentsOf: state)) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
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
