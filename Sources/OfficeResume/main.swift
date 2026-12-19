import AppKit
import ApplicationServices
import Carbon
import Darwin

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RecoveryItemsSkipped: LocalizedError {
    let count: Int
    var errorDescription: String? { "\(count) recovery item(s) could not be completed." }
}

func isNonTransientFailure(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    let text = error.localizedDescription.lowercased()
    return text.contains("timed out")
        || text.contains("did not finish in time")
        || text.contains("read-only")
        || text.contains("permission")
        || text.contains("automation:")
        || text.contains("accessibility")
        || text.contains("not installed")
        || text.contains("unavailable")
        || text.contains("exited")
        || text.contains("closed")
        || text.contains("ambiguous")
        || text.contains("relaunched")
}

/// Retry at most once after a brief backoff, only when the first attempt failed quickly
/// with a potentially transient error. A caller can also identify a bounded
/// wait whose deadline proves that the write command was never dispatched.
func retryTransient<T>(delayMilliseconds: Int = 250, maxFirstAttemptSeconds: Double = 2.0,
                       retryAfterWait: (Error) -> Bool = { _ in false },
                       _ operation: () throws -> T) throws -> T {
    let start = ProcessInfo.processInfo.systemUptime
    do {
        return try operation()
    } catch {
        if retryAfterWait(error) {
            try Task.checkCancellation()
            return try operation()
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        guard elapsed < maxFirstAttemptSeconds, !isNonTransientFailure(error) else { throw error }
        Thread.sleep(forTimeInterval: Double(delayMilliseconds) / 1000.0)
        return try operation()
    }
}

func retryTransientAsync<T>(delayMilliseconds: Int = 250, maxFirstAttemptSeconds: Double = 2.0,
                            _ operation: () async throws -> T) async throws -> T {
    let start = ProcessInfo.processInfo.systemUptime
    do {
        return try await operation()
    } catch {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        guard elapsed < maxFirstAttemptSeconds, !isNonTransientFailure(error) else { throw error }
        try await Task.sleep(nanoseconds: UInt64(delayMilliseconds) * 1_000_000)
        return try await operation()
    }
}

enum Office: String, Codable, CaseIterable, Sendable {
    case word = "com.microsoft.Word"
    case excel = "com.microsoft.Excel"
    case powerpoint = "com.microsoft.Powerpoint"
    case outlook = "com.microsoft.Outlook"

    var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: rawValue).first
    }
}

struct Window: Codable, Equatable {
    var file: URL?
    var position: CGPoint?
    var size: CGSize?
    var minimized: Bool?
}

struct Snapshot: Codable {
    let version: Int
    let captured: Date
    let apps: [String: [Window]]
    let failures: [String: String]
}

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
    return result
}

func geometry<T>(_ element: AXUIElement, _ key: String, _ type: AXValueType, _ initial: T) -> T? {
    guard let value = attribute(element, key), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var result = initial
    guard withUnsafeMutablePointer(to: &result, { AXValueGetValue(value as! AXValue, type, $0) }) else {
        return nil
    }
    return result
}

struct WindowEnumerationFailure: LocalizedError, CustomNSError {
    let status: AXError

    var errorDescription: String? { "Accessibility window enumeration failed (\(status.rawValue))" }
    static var errorDomain: String { NSOSStatusErrorDomain }
    var errorCode: Int { Int(status.rawValue) }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? "Accessibility window enumeration failed"] }

    var mayRecover: Bool {
        switch status {
        case .failure, .cannotComplete, .invalidUIElement, .noValue: return true
        default: return false
        }
    }
}

func windows(_ process: NSRunningApplication) throws -> [AXUIElement] {
    let app = AXUIElementCreateApplication(process.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 2)
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
    guard status == .success else { throw WindowEnumerationFailure(status: status) }
    guard let objects = value as? [AXUIElement] else { throw Failure("Accessibility returned an invalid window inventory.") }
    return objects
}

struct WindowAttributes {
    let document: String?
    let title: String?
    let position: CGPoint?
    let size: CGSize?
    let minimized: Bool?
}

/// Read all standard AX window attributes in a single IPC round-trip (falling back if unsupported).
func readWindowAttributes(_ element: AXUIElement) -> WindowAttributes {
    let keys = [kAXDocumentAttribute, kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute]
    var raw: CFArray?
    if AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
       let values = raw as? [AnyObject], values.count == keys.count {
        func extract<T>(_ value: AnyObject, _ type: AXValueType, _ initial: T) -> T? {
            guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            var result = initial
            return withUnsafeMutablePointer(to: &result) { AXValueGetValue(value as! AXValue, type, $0) } ? result : nil
        }
        return WindowAttributes(
            document: values[0] as? String,
            title: values[1] as? String,
            position: extract(values[2], .cgPoint, CGPoint.zero),
            size: extract(values[3], .cgSize, CGSize.zero),
            minimized: values[4] as? Bool
        )
    }
    return WindowAttributes(
        document: attribute(element, kAXDocumentAttribute) as? String,
        title: attribute(element, kAXTitleAttribute) as? String,
        position: geometry(element, kAXPositionAttribute, .cgPoint, .zero),
        size: geometry(element, kAXSizeAttribute, .cgSize, .zero),
        minimized: attribute(element, kAXMinimizedAttribute) as? Bool
    )
}

func parseLocalDocumentURL(_ text: String) -> URL? {
    if text.hasPrefix("/") { return URL(fileURLWithPath: text).standardizedFileURL }
    guard let url = URL(string: text), url.isFileURL,
          url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
    return url.standardizedFileURL
}

func documentURL(_ window: AXUIElement) -> URL? {
    guard let text = attribute(window, kAXDocumentAttribute) as? String else { return nil }
    return parseLocalDocumentURL(text)
}

func record(_ window: AXUIElement) -> Window {
    let attrs = readWindowAttributes(window)
    return Window(file: attrs.document.flatMap(parseLocalDocumentURL),
                  position: attrs.position, size: attrs.size, minimized: attrs.minimized)
}

func record(_ window: AXUIElement, file: URL?) -> Window {
    let attrs = readWindowAttributes(window)
    return Window(file: file, position: attrs.position, size: attrs.size, minimized: attrs.minimized)
}

func recordEditorWindow(_ window: AXUIElement) -> Window {
    let attrs = readWindowAttributes(window)
    return Window(file: attrs.document.flatMap(editorDocumentURL),
                  position: attrs.position, size: attrs.size, minimized: attrs.minimized)
}

func snapshot() -> Snapshot {
    var apps: [String: [Window]] = [:]
    var failures: [String: String] = [:]
    for app in Office.allCases {
        guard let process = app.running else { continue }
        do { apps[app.rawValue] = try windows(process).map(record) }
        catch { failures[app.rawValue] = error.localizedDescription }
    }
    return Snapshot(version: 1, captured: Date(), apps: apps, failures: failures)
}

func report(_ snapshot: Snapshot) {
    for app in Office.allCases {
        if let error = snapshot.failures[app.rawValue] { print("\(app): \(error)"); continue }
        guard let entries = snapshot.apps[app.rawValue] else { print("\(app): closed"); continue }
        let identified = entries.filter { $0.file != nil }.count
        print("\(app): \(entries.count) windows, \(identified) local document URLs")
    }
}

func runSubprocess(_ path: String, _ args: [String], input: String? = nil, work: URL? = nil,
                   timeout: DispatchTimeInterval = .seconds(20),
                   timeoutMessage: String? = nil) throws -> Data {
    let task = Process()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = args
    task.currentDirectoryURL = work
    task.standardOutput = stdoutPipe
    task.standardError = stderrPipe
    let stdinPipe = Pipe()
    if input != nil {
        task.standardInput = stdinPipe
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
    try task.run()
    let pid = task.processIdentifier
    let lock = NSLock()
    var done = false
    var timedOut = false
    let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
    deadline.setEventHandler {
        lock.lock()
        let shouldKill = !done && task.isRunning
        if shouldKill { timedOut = true }
        lock.unlock()
        if shouldKill { kill(pid, SIGKILL) }
    }
    deadline.schedule(deadline: .now() + timeout)
    deadline.resume()
    if let input {
        let payload = Data(input.utf8)
        let writer = stdinPipe.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            try? writer.write(contentsOf: payload)
            try? writer.close()
        }
    }
    let group = DispatchGroup()
    var outData = Data()
    var errData = Data()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    task.waitUntilExit()
    group.wait()
    lock.lock()
    done = true
    let didTimeout = timedOut
    lock.unlock()
    deadline.cancel()
    if didTimeout || (task.terminationReason == .uncaughtSignal && task.terminationStatus == SIGKILL) {
        throw Failure(timeoutMessage ?? "Automation helper timed out.")
    }
    guard task.terminationStatus == 0 else {
        let message = String(decoding: (errData.isEmpty ? outData : errData).prefix(1024), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure(message.isEmpty ? "Helper exited with status \(task.terminationStatus)" : message)
    }
    return outData
}

func place(_ element: AXUIElement, _ saved: Window) throws {
    func set(_ key: String, _ value: CFTypeRef) throws {
        let status = AXUIElementSetAttributeValue(element, key as CFString, value)
        guard status == .success else { throw Failure("setting \(key) failed (\(status.rawValue))") }
    }
    if attribute(element, kAXMinimizedAttribute) as? Bool == true {
        try set(kAXMinimizedAttribute, kCFBooleanFalse)
    }
    // Move to the destination display before sizing so a smaller primary display
    // does not clamp a larger secondary-display frame, then reapply position.
    if var point = saved.position, let value = AXValueCreate(.cgPoint, &point) {
        _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }
    if var size = saved.size, let value = AXValueCreate(.cgSize, &size) {
        try set(kAXSizeAttribute, value)
    }
    if var point = saved.position, let value = AXValueCreate(.cgPoint, &point) {
        try set(kAXPositionAttribute, value)
    }
    if saved.minimized == true { try set(kAXMinimizedAttribute, kCFBooleanTrue) }
}

func restore(_ snapshot: Snapshot) async throws {
    guard snapshot.version == 1 else { throw Failure("Unknown snapshot version") }
    guard AXIsProcessTrusted() else { throw Failure("Accessibility access is required to restore windows") }
    let apps = Office.allCases.filter { $0 != .outlook && !(snapshot.apps[$0.rawValue] ?? []).isEmpty }
    var skipped = 0
    try await runHostOperations(apps, perform: { app in
        try await beginNamedEditorCheckpoint(app, views: snapshot.apps[app.rawValue] ?? [])
    }) { app, result in
        switch result {
        case .success(let count): skipped += count
        case .failure(let error as CancellationError): throw error
        case .failure(let error as RecoveryItemsSkipped): skipped += error.count
        case .failure(let error):
            skipped += snapshot.apps[app.rawValue]?.count ?? 1
            print("\(app): \(error.localizedDescription)")
        }
    }
    if skipped > 0 { throw RecoveryItemsSkipped(count: skipped) }
}

func outlook(_ mode: String, file: URL) throws {
    guard let script = Bundle.module.url(forResource: "outlook", withExtension: "js") else {
        throw Failure("Missing Outlook adapter")
    }
    if mode == "restore" {
        for recovered in try recoverOutlookDraftText(from: file) {
            print("Recovered draft text: " + recovered.path)
        }
    }
    let outlookProcess = Office.outlook.running
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-l", "JavaScript", script.path, mode, file.path]
    let data = try runOutlookAutomation(process, timeout: .seconds(mode == "restore" ? 40 : 15))
    if mode == "capture" {
        guard var result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = result["windows"] as? [[String: Any]] else { throw Failure("Invalid Outlook result") }
        let windows = captureOutlookDraftText(entries, process: outlookProcess)
        result["windows"] = windows
        try JSONSerialization.data(withJSONObject: result).write(to: file, options: .withoutOverwriting)
        print("Captured Outlook windows by kind:", Dictionary(grouping: windows, by: { $0["kind"] as? String ?? "unresolved" }).mapValues { $0.count })
    } else {
        let result = try JSONSerialization.jsonObject(with: data) as? [String: Int]
        guard let restored = result?["restored"], let skipped = result?["skipped"] else {
            throw Failure("Invalid Outlook restore result")
        }
        print("Restored Outlook windows: \(restored). Skipped: \(skipped).")
    }
}

umask(0o077)
#if OFFICE_RESUME_TEST_DRIVER
do { try await runDiagnosticDriver() }
catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
#else
// Setup launches the signed app briefly so Service Management sees its owner.
if ProcessInfo.processInfo.environment["OFFICE_RESUME_REMOVE_LOGIN_ITEM"] == "1" {
    do {
        try OpenAtLogin.removeRegistration()
        if Bundle.main.object(forInfoDictionaryKey: "OfficeResumeRequiresSubscription") as? Bool == true {
            try Subscription.removeSavedSession()
        }
        exit(0)
    }
    catch { FileHandle.standardError.write(Data(error.localizedDescription.utf8)); exit(1) }
}
MainActor.assumeIsolated {
    let application = NSApplication.shared
    let menuController = OfficeMenuController()
    application.setActivationPolicy(.accessory)
    application.delegate = menuController
    withExtendedLifetime(menuController) { application.run() }
}
#endif
