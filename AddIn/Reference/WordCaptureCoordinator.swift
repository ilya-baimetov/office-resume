// Historical coordinator for the Word template and AppleScriptTask bridge.
import AppKit
import Carbon
import Darwin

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
        let names = unsupported.map { String(describing: $0) }.joined(separator: ", ")
        var message = "Session left open. Missing planned-quit adapters for " + names + "."
        if let excel = Office.excel.running {
            let target = NSAppleEventDescriptor(processIdentifier: excel.processIdentifier)
            do { message += " Excel workbooks: " + (try excelInventory(target)) + "." }
            catch { message += " Excel workbook inventory unavailable." }
        }
        throw Failure(message)
    }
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

// Word can finish its macro without processing Application.Quit. The template
// acknowledges closure only after closing every captured document on its UI thread.
private func finishEmptyWordQuit(_ process: NSRunningApplication) throws {
    let target = NSAppleEventDescriptor(processIdentifier: process.processIdentifier)
    let count = NSAppleEventDescriptor(eventClass: kAECoreSuite, eventID: kAECountElements,
                                       targetDescriptor: target, returnID: -1, transactionID: 0)
    count.setParam(NSAppleEventDescriptor.null(), forKeyword: keyDirectObject)
    count.setParam(NSAppleEventDescriptor(typeCode: cDocument), forKeyword: keyAEObjectClass)
    let counted = try count.sendEvent(options: [.waitForReply, .neverInteract], timeout: 5)
    guard (counted.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0) == 0,
          let total = counted.paramDescriptor(forKeyword: keyDirectObject),
          total.descriptorType == typeSInt32 || total.descriptorType == typeSInt16,
          total.int32Value == 0 else { throw Failure("Word has not confirmed an empty document session") }
    let quit = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEQuitApplication,
                                      targetDescriptor: target, returnID: -1, transactionID: 0)
    // Never discard a new document that arrived after the count.
    quit.setParam(NSAppleEventDescriptor(enumCode: UInt32(kAEAsk)), forKeyword: keyAESaveOptions)
    _ = try quit.sendEvent(options: [.noReply, .neverInteract], timeout: 5)
}

func wordCommand(_ command: String) async throws {
    if command == "quit-office" { try wordOnlyGuard() }
    guard let lock = try WordCommandLock(wordSessionRoot) else { throw Failure("Another Word session command is running") }
    defer { withExtendedLifetime(lock) {} }
    if command == "resume-office" {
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
        let closed = wordSessionRoot.appendingPathComponent("requests/\(id)/closed")
        // NSRunningApplication termination notifications depend on a run loop.
        // The CLI must also observe an exit that already reached the kernel.
        func wordExited() -> Bool {
            process.isTerminated || (Darwin.kill(process.processIdentifier, 0) == -1 && errno == ESRCH)
        }
        if !wordExited(), (try? String(contentsOf: closed, encoding: .utf8)) == id {
            do { try finishEmptyWordQuit(process) }
            catch { if !wordExited() { eventError = error } }
        }
        for _ in 0..<100 where !wordExited() { try await Task.sleep(nanoseconds: 100_000_000) }
        guard wordExited() else {
            let reason = eventError.map { " " + $0.localizedDescription } ?? ""
            throw Failure("Checkpoint \(id) is complete. Word is still running." + reason)
        }
        print("Word quit. Session \(id) awaits Resume Office.")
    }
}
