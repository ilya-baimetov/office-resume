import AppKit
import ApplicationServices
import Carbon
import CryptoKit

typealias OutlookEntry = [String: Any]

// Cancellation and Process.run share a lock, including cancellation before dispatch
// to the detached worker. Only the child we launched can receive the signal.
final class OutlookCaptureLaunch: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var child: Process?

    func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try process.run()
        child = process
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let child, child.isRunning { kill(child.processIdentifier, SIGKILL) }
    }
}

// A Mac menu tracking loop can keep Outlook responsive to Accessibility while its
// Apple event queue waits indefinitely. Stop only our osascript child on expiry.
func runOutlookAutomation(_ process: Process, timeout: DispatchTimeInterval, launch: OutlookCaptureLaunch = .init()) throws -> Data {
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    try launch.start(process)
    let pid = process.processIdentifier
    let lock = NSLock()
    var done = false
    var timedOut = false
    let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
    deadline.setEventHandler {
        lock.lock()
        let shouldKill = !done && process.isRunning
        if shouldKill { timedOut = true }
        lock.unlock()
        if shouldKill { kill(pid, SIGKILL) }
    }
    deadline.schedule(deadline: .now() + timeout)
    deadline.resume()
    // Drain both pipes concurrently while the helper runs: a rich message can exceed pipe capacity.
    let group = DispatchGroup()
    var bytes = Data()
    var errBytes = Data()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        bytes = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        errBytes = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    process.waitUntilExit()
    group.wait()
    lock.lock()
    done = true
    let didTimeout = timedOut
    lock.unlock()
    deadline.cancel()
    if didTimeout || (process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL) {
        throw Failure("Outlook automation did not finish in time. Close any open Outlook menu or dialog and retry.")
    }
    guard process.terminationStatus == 0 else {
        let detail = String(decoding: errBytes.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure(detail.isEmpty ? "Outlook did not complete window automation." : "Outlook automation failed: \(detail)")
    }
    return bytes
}

private func outlookScriptBytes(_ operation: String, file: URL) throws -> Data {
    guard let url = Bundle.module.url(forResource: "outlook", withExtension: "js") else {
        throw Failure("The Outlook adapter is missing.")
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-l", "JavaScript", url.path, operation, file.path]
    return try runOutlookAutomation(process, timeout: .seconds(operation.hasSuffix("-restore") ? 40 : 15))
}

private func outlookScript(_ operation: String, file: URL) throws -> [String: Any] {
    func invoke() throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: outlookScriptBytes(operation, file: file)) as? [String: Any] else {
            throw Failure("Outlook did not complete window automation.")
        }
        return result
    }
    if operation == "capture" || operation == "automatic-capture" {
        return try retryTransient { try invoke() }
    }
    return try invoke()
}

private func axList(_ element: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
    attribute(element, name) as? [AXUIElement] ?? []
}

private func axElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

// Folder and message rows can be numerous. Only walk rows explicitly requested below.
private func outlookControls(_ root: AXUIElement) throws -> [AXUIElement] {
    var pending = [root], seen = Set<AXUIElement>(), result: [AXUIElement] = []
    while let view = pending.popLast() {
        guard seen.insert(view).inserted else { continue }
        guard seen.count <= 4096 else { throw Failure("Outlook's accessible controls are incomplete.") }
        result.append(view)
        let role = attribute(view, kAXRoleAttribute) as? String
        if role != kAXTableRole && role != kAXOutlineRole && role != kAXTextAreaRole {
            // Push reversed so popLast() visits children in document order.
            pending += axList(view).reversed()
        }
    }
    return result
}

func outlookDraftFields(_ window: AXUIElement) -> [AXUIElement] {
    let fields = (try? outlookControls(window)) ?? []
    let composeIDs = ["subjectTextField", "toTextField", "ccTextField", "bccTextField", "accountPicker"]
    guard fields.contains(where: { attribute($0, kAXIdentifierAttribute) as? String == "subjectTextField" }) else { return [] }
    return fields.filter { element in
        if let id = attribute(element, kAXIdentifierAttribute) as? String, composeIDs.contains(id) { return true }
        guard attribute(element, kAXRoleAttribute) as? String == kAXTextAreaRole else { return false }
        var editable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &editable) == .success && editable.boolValue
    }
}

private func axLabel(_ element: AXUIElement, equals label: String) -> Bool {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
        attribute(element, $0) as? String == label
    }
}

private func waitForOutlook<T>(_ seconds: Double = 5, _ failure: String = "Outlook did not confirm the requested window or draft.",
                               window: AXUIElement? = nil, dispatch: (() throws -> Void)? = nil,
                               deadlineError: (() -> Error)? = nil, _ read: () throws -> T?) throws -> T {
    try Task.checkCancellation()
    if dispatch == nil, let value = try read() { return value }
    let process = try requireOutlook()
    let app = AXUIElementCreateApplication(process.processIdentifier)
    var subscriptions = [(app, kAXWindowCreatedNotification), (app, kAXFocusedUIElementChangedNotification),
                         (window ?? app, kAXLayoutChangedNotification)]
    if let window { subscriptions.append((window, kAXSelectedChildrenChangedNotification)) }
    let changes = OutlookFolderChanges(process: process, subscriptions: subscriptions)
    if let dispatch {
        // Subscribe before the command so its first window event can wake this wait.
        try dispatch()
        try Task.checkCancellation()
        if let value = try read() { return value }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    while ProcessInfo.processInfo.systemUptime < deadline, changes.wait(until: deadline) {
        try Task.checkCancellation()
        if let value = try read() { return value }
    }
    try Task.checkCancellation()
    guard let value = try read() else { throw deadlineError?() ?? Failure(failure) }
    return value
}

private func requireOutlook() throws -> NSRunningApplication {
    guard AXIsProcessTrusted(), let process = Office.outlook.running, !process.isTerminated else {
        throw Failure("Outlook and Accessibility access are required.")
    }
    return process
}

private func composeEntryWindow(_ entry: OutlookEntry, _ process: NSRunningApplication) throws -> AXUIElement {
    try composeEntryWindow(entry, windows(process))
}

private func composeEntryWindow(_ entry: OutlookEntry, _ views: [AXUIElement]) throws -> AXUIElement {
    guard let key = OutlookWindowKey(entry) else { throw Failure("Outlook compose window is unidentified.") }
    let matches = views.filter { OutlookWindowKey($0) == key }
    guard matches.count == 1 else { throw Failure("Outlook compose window changed during capture.") }
    return matches[0]
}

@discardableResult
private func checkMailSurface(_ window: AXUIElement) throws -> [AXUIElement] {
    let controls = try outlookControls(window)
    if controls.contains(where: { control in
        let id = attribute(control, kAXIdentifierAttribute) as? String
        let role = attribute(control, kAXRoleAttribute) as? String
        return id == "toTextField" || id == "subjectTextField" || role == kAXSheetRole ||
            (role == kAXButtonRole && axLabel(control, equals: "Send"))
    }) { throw Failure("An inline draft or dialog is open. Outlook kept it open.") }
    return controls
}

// The main window's compose controls can represent an inline reply. Ask Outlook itself
// to move that editor to a window before capturing. Only its own pop-out button is used.
private func popOutOutlookReplies(_ process: NSRunningApplication, state: [String: Any]) throws -> (attempted: Bool, failed: Int) {
    var attempted = false, failed = 0
    guard let entries = state["windows"] as? [OutlookEntry] else { throw Failure("Outlook could not list its main views.") }
    for entry in entries where entry["kind"] as? String == "mainWindow" && entry["view"] as? String == "mail view" {
        try Task.checkCancellation()
        do {
            let main = try composeEntryWindow(entry, process)
            let controls = try outlookControls(main)
            guard controls.contains(where: { attribute($0, kAXRoleAttribute) as? String == kAXButtonRole &&
                axLabel($0, equals: "Send") }) else { continue }
            attempted = true
            _ = try popOutDraft(in: main, process: process)
        } catch is CancellationError { throw CancellationError() }
        catch { failed += 1 }
    }
    return (attempted, failed)
}

private func popOutDraft(in main: AXUIElement, process: NSRunningApplication,
                         restoring entry: OutlookEntry? = nil, allowUnloaded: Bool = false,
                         beforeDispatch: () throws -> Void = {}) throws -> AXUIElement {
    let fields = composeText(in: main)
    if let entry, let fields, !sameCompose(entry, fields) {
        throw Failure("The inline Outlook draft changed before reopening it.")
    }
    guard let subject = fields?["subject"] ?? (allowUnloaded ? entry?["subject"] as? String : nil) else {
        throw Failure("The inline Outlook editor could not be identified.")
    }
    let controls = try outlookControls(main)
    let actions = controls.filter { button in
        attribute(button, kAXRoleAttribute) as? String == kAXButtonRole &&
        attribute(button, kAXIdentifierAttribute) as? String == "fullMessageComposeButton" &&
        axLabel(button, equals: "Continue message in a separate window")
    }
    let previous = Set(try windows(process))
    guard let button = actions.only else { throw Failure("Outlook did not expose a unique pop-out action.") }
    try Task.checkCancellation()
    if fields == nil, try !hasComposeSubject(main, subject: subject) {
        throw Failure("The inline Outlook draft changed before reopening it.")
    }
    try beforeDispatch()
    guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
        throw Failure("The inline reply remains open. Outlook did not expose its pop-out action.")
    }
    let draft: AXUIElement = try waitForOutlook(6, "Outlook did not expose the separate draft window.") {
        let added = try windows(process).filter { !previous.contains($0) }
        guard let draft = added.only, try hasComposeSubject(draft, subject: subject) else { return nil }
        return draft
    }
    // On cold launch the detached WebKit editor can have zero AX children while
    // behind another Office app. Its subject field is available before its body.
    try focusOutlookWindow(draft, process: process)
    // Restore verifies the new editor against the checkpoint. During quit,
    // also require the original surface to clear before capturing or closing it.
    if entry == nil {
        let _: Bool = try waitForOutlook(6, "Outlook did not finish opening the same inline reply in a separate window.") {
            guard let detached = composeText(in: draft), detached == fields,
                  (try? checkMailSurface(main)) != nil else { return nil }
            return true
        }
    }
    return draft
}

private func hasComposeSubject(_ window: AXUIElement, subject: String?) throws -> Bool {
    guard let subject else { return false }
    let fields = try outlookControls(window).filter { attribute($0, kAXIdentifierAttribute) as? String == "subjectTextField" }
    return outlookSubjectsMatch(subject, fields.only.flatMap { attribute($0, kAXValueAttribute) as? String })
}

// A scriptable message can expose only bounds. A full-key and a bounds-only
// match are still ambiguous when they both identify the same live window.
struct OutlookWindowIndex {
    private var named: [OutlookWindowKey: [Int]] = [:]
    private var unnamed: [[Double]: [Int]] = [:]

    init(_ entries: [OutlookEntry]) {
        for (index, entry) in entries.enumerated() {
            if let key = OutlookWindowKey(entry) {
                named[key, default: []].append(index)
            } else if ["draft", "message"].contains(entry["kind"] as? String ?? ""),
                      let bounds = entry["bounds"] as? [String: Double] {
                let rect = ["x", "y", "width", "height"].compactMap { bounds[$0] }
                if rect.count == 4 { unnamed[rect, default: []].append(index) }
            }
        }
    }

    func match(_ key: OutlookWindowKey) -> Int? {
        let byBounds = unnamed[[key.x, key.y, key.width, key.height]]
        if let exact = named[key] { return byBounds == nil ? exact.only : nil }
        return byBounds?.only
    }
}

private func inspectOutlook(_ process: NSRunningApplication, file: URL, save: Bool, initial: [String: Any]? = nil,
                            automatic: Bool = false, requireAllViews: Bool = false,
                            preRead: [(view: AXUIElement, key: OutlookWindowKey?)]? = nil,
                            onSaveStatus: ((AXUIElement, Bool) -> Void)? = nil) throws -> [OutlookEntry] {
    let result = try initial ?? outlookScript(save ? "prepare" : "capture", file: file)
    guard let entries = result["windows"] as? [OutlookEntry] else { throw Failure("Incomplete Outlook inventory.") }
    let liveViews = try preRead ?? windows(process).map { ($0, OutlookWindowKey($0)) }
    var enriched = captureOutlookDraftText(entries, process: process, preRead: liveViews, onSaveStatus: onSaveStatus)
    let windowIndex = OutlookWindowIndex(enriched)
    // Match in both directions so a closed window cannot survive in the checkpoint.
    var matched = Set<Int>()
    var inlineDrafts: [OutlookEntry] = []
    var unidentifiedViews = 0
    for (view, parsedKey) in liveViews {
        guard let key = parsedKey else {
            if automatic && !requireAllViews { continue }
            if save { unidentifiedViews += 1; continue }
            throw Failure("An Outlook window could not be identified.")
        }
        guard let index = windowIndex.match(key), matched.insert(index).inserted else {
            if automatic && !requireAllViews { continue }
            if save { unidentifiedViews += 1; continue }
            throw Failure("An Outlook window changed or was not inventoried.")
        }
        if enriched[index]["kind"] as? String == "mainWindow" {
            if automatic {
                if let fields = composeText(in: view), let subject = fields["subject"] {
                    // Leave an inline reply where the user is editing it. Reopen the
                    // native mailbox draft after Outlook has saved it on ordinary quit.
                    let mainTitle = (enriched[index]["title"] as? String) ?? (attribute(view, kAXTitleAttribute) as? String) ?? ""
                    let accountFromTitle = mainTitle.range(of: " • ").map { String(mainTitle[$0.upperBound...]) }
                    let account = (accountFromTitle?.isEmpty == false ? accountFromTitle : fields["from"]) ?? ""
                    let title = account.isEmpty ? subject : "\(subject) • \(account)"
                    var draft: OutlookEntry = ["kind": "draftText", "title": title, "inline": true]
                    if !account.isEmpty { draft["accountLabel"] = account }
                    draft.merge(fields) { _, value in value }
                    inlineDrafts.append(draft)
                }
            }
            do {
                let controls = !automatic ? try checkMailSurface(view) : nil
                if enriched[index]["view"] as? String == "mail view" {
                    let outline: AXUIElement?
                    if let controls { outline = folderOutline(in: controls) }
                    else { outline = try folderOutline(in: view) }
                    if let outline, let row = axList(outline, kAXSelectedRowsAttribute).only {
                        enriched[index]["folderPath"] = try folderPath(row)
                    }
                }
            } catch {
                guard save else { throw error }
                enriched[index]["kind"] = "unprotected"
                if let fields = composeText(in: view) { enriched[index].merge(fields) { _, value in value } }
            }
        }
    }
    if requireAllViews && matched.count != enriched.count {
        throw Failure("An Outlook inventory entry had no matching Accessibility window.")
    }
    if automatic {
        return enriched.enumerated().compactMap { index, entry in
            guard matched.contains(index), ["mainWindow", "draft", "message", "draftText"].contains(entry["kind"] as? String ?? "")
            else { return nil }
            return entry
        } + inlineDrafts
    }
    if save {
        for index in enriched.indices where !matched.contains(index) {
            enriched[index]["kind"] = "unprotected"
        }
        return enriched + Array(repeating: ["kind": "unprotected"], count: unidentifiedViews)
    }
    guard matched.count == enriched.count else { throw Failure("An Outlook inventory entry had no matching Accessibility window.") }
    guard enriched.allSatisfy({ ["mainWindow", "draft", "message", "draftText"].contains($0["kind"] as? String ?? "") })
    else { throw Failure("An Outlook window could not be verified for recovery.") }
    return enriched
}

func verifyUnchangedOutlookWindows<View: Hashable>(initial: [View], current: [View]) throws {
    guard initial.count == current.count, Set(initial) == Set(current) else {
        throw Failure("An Outlook window opened or closed during inventory.")
    }
}

struct OutlookAutomaticCache {
    let pid: pid_t
    let launch: Date
    let initial: [String: Any]
    private let windowKeys: Set<OutlookWindowKey>

    // Keep script output only for main views and generic windows that AX
    // identified as compose editors. Scriptable items need a fresh mailbox read.
    init?(pid: pid_t, launch: Date?, initial: [String: Any], captured: [OutlookEntry],
          liveKeys: () throws -> [OutlookWindowKey?]) rethrows {
        guard let launch, let raw = initial["windows"] as? [OutlookEntry], !raw.isEmpty,
              raw.allSatisfy({ entry in
                  if entry["kind"] as? String == "mainWindow" { return (entry["view"] as? String)?.isEmpty == false }
                  return entry["kind"] as? String == "unresolved" && entry["windowClass"] as? String == "window"
              }) else { return nil }
        let keys = Set(raw.compactMap(OutlookWindowKey.init))
        guard keys.count == raw.count else { return nil }
        self.pid = pid
        self.launch = launch
        self.initial = initial
        self.windowKeys = keys
        guard covers(captured), matches(try liveKeys()) else { return nil }
    }

    private func matches(_ keys: [OutlookWindowKey?]) -> Bool {
        keys.count == windowKeys.count && Set(keys.compactMap { $0 }) == windowKeys
    }

    private func covers(_ captured: [OutlookEntry]) -> Bool {
        let windows = captured.filter { $0["inline"] as? Bool != true }
        return windows.allSatisfy { ["mainWindow", "draftText"].contains($0["kind"] as? String ?? "") }
            && matches(windows.map(OutlookWindowKey.init))
    }

    func refreshed(pid: pid_t, launch: Date?, before: () throws -> [OutlookWindowKey?],
                   inspect: () throws -> [OutlookEntry], after: () throws -> [OutlookWindowKey?]) throws -> [OutlookEntry]? {
        guard pid == self.pid, launch == self.launch, matches(try before()) else { return nil }
        let captured = try inspect()
        guard covers(captured), matches(try after()) else { return nil }
        return captured
    }
}

func captureAutomaticOutlook(_ process: NSRunningApplication, file: URL) async throws -> Data? {
    try await captureAutomaticOutlook(process, file: file, views: nil, cache: nil).data
}

func captureAutomaticOutlook(_ process: NSRunningApplication, file: URL, views: [AXUIElement]? = nil,
                             cache: OutlookAutomaticCache? = nil,
                             requireAllViews: Bool = false) async throws -> (data: Data?, cache: OutlookAutomaticCache?) {
    let access = await MainActor.run { AutomationSetup().probe }(process.processIdentifier, false)
    guard access == .allowed else { throw Failure("Outlook Automation: \(access.label)") }
    if let cache {
        do {
            let initialViews = try (views ?? windows(process)).map { (view: $0, key: OutlookWindowKey($0)) }
            let entries = try cache.refreshed(pid: process.processIdentifier, launch: process.launchDate) {
                initialViews.map(\.key)
            } inspect: {
                try inspectOutlook(process, file: file, save: false, initial: cache.initial,
                                   automatic: true, requireAllViews: true, preRead: initialViews)
            } after: {
                try windows(process).map(OutlookWindowKey.init)
            }
            if let entries {
                try Task.checkCancellation()
                let data = try JSONSerialization.data(withJSONObject: ["version": 1, "windows": entries], options: [.sortedKeys])
                return (data, cache)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall through to a fresh outlook.js inspection when cached state no longer matches live windows.
        }
    }
    guard let url = Bundle.module.url(forResource: "outlook", withExtension: "js") else {
        throw Failure("The Outlook adapter is missing.")
    }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    child.arguments = ["-l", "JavaScript", url.path, "automatic-capture", file.path]
    let launch = OutlookCaptureLaunch()
    let data = try await withTaskCancellationHandler {
        do {
            return try await Task.detached(priority: .utility) {
                try runOutlookAutomation(child, timeout: .seconds(15), launch: launch)
            }.value
        } catch {
            try Task.checkCancellation()
            throw error
        }
    } onCancel: { launch.cancel() }
    try Task.checkCancellation()
    guard !process.isTerminated, let initial = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw Failure("Outlook closed during background capture")
    }
    let entries = try inspectOutlook(process, file: file, save: false, initial: initial, automatic: true,
                                     requireAllViews: requireAllViews)
    let nextCache = try? OutlookAutomaticCache(pid: process.processIdentifier, launch: process.launchDate,
                                               initial: initial, captured: entries) {
        try windows(process).map(OutlookWindowKey.init)
    }
    let encoded = entries.isEmpty ? nil : try JSONSerialization.data(withJSONObject: ["version": 1, "windows": entries], options: [.sortedKeys])
    return (encoded, nextCache)
}

private func focusOutlookWindow(_ window: AXUIElement, process: NSRunningApplication) throws {
    let app = AXUIElementCreateApplication(process.processIdentifier)
    guard !process.isTerminated else { throw Failure("Outlook closed during recovery.") }
    if attribute(window, kAXMinimizedAttribute) as? Bool == true {
        _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }
    if !process.isActive {
        _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if !process.isActive { process.activate(options: [.activateIgnoringOtherApps]) }
    }
    guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else {
        throw Failure("Outlook could not focus the selected window.")
    }
    let _: Bool = try waitForOutlook(2) {
        guard process.isActive, axElement(app, kAXFocusedWindowAttribute) == window,
              axList(window, "AXSheets").isEmpty else { return nil }
        return true
    }
}

private final class OutlookMenuShortcutCache {
    private let lock = NSLock()
    private var pid: pid_t?
    private var items: [String: AXUIElement] = [:]

    func get(pid: pid_t, char: String) -> AXUIElement? {
        lock.lock()
        defer { lock.unlock() }
        guard self.pid == pid else { return nil }
        return items[char]
    }

    func set(_ item: AXUIElement, pid: pid_t, char: String) {
        lock.lock()
        defer { lock.unlock() }
        if self.pid != pid {
            self.pid = pid
            items.removeAll()
        }
        items[char] = item
    }
}

private let outlookMenuCache = OutlookMenuShortcutCache()

private func isMatchingEnabledMenuItem(_ item: AXUIElement, target: String) -> Bool {
    guard let cmd = attribute(item, kAXMenuItemCmdCharAttribute) as? String,
          cmd.uppercased() == target else { return false }
    let modifiers = (attribute(item, kAXMenuItemCmdModifiersAttribute) as? Int) ?? 0
    return modifiers == 0 && attribute(item, kAXEnabledAttribute) as? Bool != false
}

/// Find a plain-Command menu item by its shortcut character (locale- and keyboard-layout-independent).
private func outlookMenuShortcut(_ char: String, process: NSRunningApplication) -> AXUIElement? {
    let pid = process.processIdentifier
    let target = char.uppercased()
    if let cached = outlookMenuCache.get(pid: pid, char: target),
       isMatchingEnabledMenuItem(cached, target: target) {
        return cached
    }
    let app = AXUIElementCreateApplication(pid)
    guard let bar = axElement(app, kAXMenuBarAttribute) else { return nil }
    let topItems = axList(bar)
    // Prioritize the File menu (index 2 on macOS: Apple, App, File) before scanning remaining menus.
    let ordered = topItems.count > 2
        ? [topItems[2]] + topItems.enumerated().compactMap { $0.offset == 2 ? nil : $0.element }
        : topItems
    for topItem in ordered {
        for submenu in axList(topItem) {
            for item in axList(submenu) {
                if isMatchingEnabledMenuItem(item, target: target) {
                    outlookMenuCache.set(item, pid: pid, char: target)
                    return item
                }
            }
        }
    }
    return nil
}

/// Resolve the virtual keycode for a lowercase ASCII character under the active keyboard layout.
private func keycodeForActiveLayout(_ character: Character, fallback: CGKeyCode) -> CGKeyCode {
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
    let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    let wanted = String(character).lowercased()
    return data.withUnsafeBytes { buffer -> CGKeyCode in
        guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return fallback }
        for code in UInt16(0)..<UInt16(128) {
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                        &deadKeyState, chars.count, &length, &chars)
            if status == noErr, length > 0,
               String(utf16CodeUnits: chars, count: length).lowercased() == wanted {
                return CGKeyCode(code)
            }
        }
        return fallback
    }
}

// Resolve the menu or keyboard route first. The scan may take long enough for
// the user to move focus or select a different draft before dispatch.
func dispatchOutlookCommand(resolve: () throws -> (() throws -> Void),
                            confirm: () throws -> Void, beforeDispatch: () -> Void = {}) throws {
    let action = try resolve()
    try confirm()
    beforeDispatch()
    try action()
}

private func requireOutlookCommandFocus(_ window: AXUIElement, process: NSRunningApplication) throws {
    try Task.checkCancellation()
    let app = AXUIElementCreateApplication(process.processIdentifier)
    guard process.isActive, axElement(app, kAXFocusedWindowAttribute) == window,
          axList(window, "AXSheets").isEmpty else { throw Failure("Outlook focus changed before the command.") }
}

private func sendOutlookCommand(_ char: Character, fallbackKey: CGKeyCode, window: AXUIElement, process: NSRunningApplication,
                                checkSelection: () throws -> Void = {}, beforeDispatch: () -> Void = {}) throws {
    try focusOutlookWindow(window, process: process)
    try dispatchOutlookCommand {
        if let item = outlookMenuShortcut(String(char), process: process) {
            return {
                guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
                    throw Failure("Outlook did not confirm the menu command.")
                }
            }
        }
        let key = keycodeForActiveLayout(char, fallback: fallbackKey)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw Failure("The Outlook keyboard command is unavailable.")
        }
        return {
            for event in [down, up] {
                event.flags = .maskCommand
                event.postToPid(process.processIdentifier)
            }
        }
    } confirm: {
        try requireOutlookCommandFocus(window, process: process)
        try checkSelection()
    } beforeDispatch: {
        beforeDispatch()
    }
}

private func isBlankOutlookSubject(_ subject: String) -> Bool {
    subject.trimmingCharacters(in: .whitespaces).isEmpty
}

private func outlookSubjectsMatch(_ expected: String, _ observed: String?) -> Bool {
    guard let observed else { return false }
    return expected == observed || (isBlankOutlookSubject(expected) && isBlankOutlookSubject(observed))
}

func accountForDraft(_ entry: [String: Any]) throws -> String {
    guard let subject = entry["subject"] as? String, !subject.contains("\n") else {
        throw Failure("Outlook could not identify the account and subject of an open draft.")
    }
    if let title = entry["title"] as? String, title.hasPrefix(subject + " • ") {
        let account = String(title.dropFirst((subject + " • ").count))
        if !account.isEmpty { return account }
    }
    if isBlankOutlookSubject(subject),
       let title = entry["title"] as? String, let separator = title.range(of: " • ", options: .backwards),
       separator.upperBound != title.endIndex {
        return String(title[separator.upperBound...])
    }
    if entry["inline"] as? Bool == true || isBlankOutlookSubject(subject) {
        if let account = entry["accountLabel"] as? String, !account.isEmpty { return account }
        if let from = entry["from"] as? String, !from.isEmpty { return from }
    }
    throw Failure("Outlook could not identify the account and subject of an open draft.")
}

// Outlook exposes the Drafts outline row's account via AXDisclosedByRow. Its message cell
// describes the correspondent, subject and display time, separated by commas and spacing.
func outlookDraftCellMatches(_ description: String, subject: String, recipients: [String] = []) -> Bool {
    guard let senderEnd = description.range(of: ", "),
          let suffix = description.range(of: ",     ", options: .backwards,
                                        range: senderEnd.upperBound..<description.endIndex) else { return false }
    let content = description[..<suffix.lowerBound]
    let time = content.range(of: ",     ", options: .backwards,
                             range: senderEnd.upperBound..<content.endIndex)
    let end = time?.lowerBound ?? suffix.lowerBound
    let columns = description[..<end]
    let labels = recipients.flatMap { $0.split(whereSeparator: \.isNewline) }
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    // A comma in a correspondent is indistinguishable from a subject comma in
    // the cell description alone. Match the complete captured recipient column.
    let blankSubject = isBlankOutlookSubject(subject)
    if blankSubject {
        // Require the captured recipient column. Otherwise a comma in
        // a recipient can masquerade as an empty subject.
        let correspondent = labels.isEmpty ? "(no recipient)" : labels.joined(separator: ", ")
        let prefix = correspondent + ", "
        let unpadded = columns.drop(while: \.isWhitespace)
        guard unpadded.hasPrefix(prefix) else { return false }
        let value = unpadded.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).lowercased()
        return ["", "(no subject)", "no subject"].contains(value)
    }
    if labels.count > 1 || labels.contains(where: { $0.contains(",") }) {
        return columns.trimmingCharacters(in: .whitespaces) == labels.joined(separator: ", ") + ", " + subject
    }
    return description[senderEnd.upperBound..<end] == subject
}

private func folderPath(_ row: AXUIElement) throws -> [String] {
    var path: [String] = [], parent: AXUIElement? = row, seen = Set<AXUIElement>()
    while let current = parent {
        guard seen.insert(current).inserted, seen.count <= 24 else { throw Failure("Unrecognized Outlook folder hierarchy.") }
        let controls = try outlookControls(current)
        let label = controls.filter { attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole }
            .compactMap { attribute($0, kAXValueAttribute) as? String }.first { !$0.isEmpty }
        let cell = controls.first { attribute($0, kAXRoleAttribute) as? String == kAXCellRole }
        guard let name = label ?? cell.flatMap({ attribute($0, kAXDescriptionAttribute) as? String }), !name.isEmpty
        else { throw Failure("An Outlook folder has no accessible name.") }
        path.append(name)
        parent = axElement(current, "AXDisclosedByRow")
    }
    return path.reversed()
}

private func folderOutline(in controls: [AXUIElement]) -> AXUIElement? {
    controls.filter { attribute($0, kAXRoleAttribute) as? String == kAXOutlineRole &&
        !axList($0, kAXSelectedRowsAttribute).isEmpty }.only
}

private func folderOutline(in window: AXUIElement) throws -> AXUIElement? {
    folderOutline(in: try outlookControls(window))
}

// This observer exists only during an explicit restore and runs on its calling thread.
private final class OutlookFolderChanges {
    private let runLoop = CFRunLoopGetCurrent()
    private let mode = CFRunLoopMode(rawValue: "OfficeResume.OutlookFolderChanges" as CFString)
    private var observer: AXObserver?
    private var changed = false

    convenience init(process: NSRunningApplication, window: AXUIElement, outline: AXUIElement) {
        self.init(process: process, subscriptions: [(outline, kAXSelectedRowsChangedNotification),
                  (outline, kAXRowCountChangedNotification), (window, kAXLayoutChangedNotification)])
    }

    init(process: NSRunningApplication, subscriptions: [(AXUIElement, String)]) {
        var created: AXObserver?
        guard AXObserverCreate(process.processIdentifier, { _, _, _, context in
            guard let context else { return }
            Unmanaged<OutlookFolderChanges>.fromOpaque(context).takeUnretainedValue().changed = true
        }, &created) == .success, let created else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        var subscribed = false
        for (element, notification) in subscriptions {
            if AXObserverAddNotification(created, element, notification as CFString, context) == .success {
                subscribed = true
            }
        }
        if subscribed {
            observer = created
            CFRunLoopAddSource(runLoop, AXObserverGetRunLoopSource(created), mode)
        }
    }

    deinit {
        if let observer {
            CFRunLoopRemoveSource(runLoop, AXObserverGetRunLoopSource(observer), mode)
        }
    }

    // If Outlook omits the notification, the caller takes one final reading at the deadline.
    func wait(until deadline: TimeInterval) -> Bool {
        while !changed {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            guard observer != nil else {
                Thread.sleep(forTimeInterval: remaining)
                return false
            }
            // Another observer on this thread can wake the shared run loop.
            // Keep waiting for this observer's own notification or the deadline.
            guard CFRunLoopRunInMode(mode, remaining, true) == .handledSource else { break }
        }
        let receivedChange = changed
        changed = false
        return receivedChange
    }
}

func observeOutlookFolder<T>(timeout: TimeInterval = 2, waitForChange: (TimeInterval) -> Bool,
                             read: () throws -> T?) throws -> T? {
    func readCurrent() throws -> T? {
        try Task.checkCancellation()
        do { return try read() }
        catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    if let current = try readCurrent() { return current }
    while ProcessInfo.processInfo.systemUptime < deadline, waitForChange(deadline) {
        if let current = try readCurrent() { return current }
    }
    guard timeout > 0 else { return nil }
    return try readCurrent()
}

func outlookFolderTargets<View>(saved: [OutlookEntry], bindings: [OutlookEntry], windows: [View],
                                key: (View) -> OutlookWindowKey?) -> [(window: View, path: [String], key: OutlookWindowKey)] {
    let keyedWindows = Dictionary(grouping: windows.compactMap { window in key(window).map { ($0, window) } }, by: { $0.0 })
    let requests = bindings.compactMap { binding -> (Int, OutlookWindowKey, [String])? in
        guard let index = binding["index"] as? Int, saved.indices.contains(index),
              saved[index]["kind"] as? String == "mainWindow", saved[index]["view"] as? String == "mail view",
              let path = saved[index]["folderPath"] as? [String], !path.isEmpty,
              let identity = OutlookWindowKey(binding) else { return nil }
        return (index, identity, path)
    }
    let byIndex = Dictionary(grouping: requests, by: { $0.0 })
    let byIdentity = Dictionary(grouping: requests, by: { $0.1 })
    return requests.compactMap { index, identity, path in
        guard byIndex[index]?.count == 1, byIdentity[identity]?.count == 1,
              let window = keyedWindows[identity]?.only?.1 else { return nil }
        return (window, path, identity)
    }
}

private func restoreOutlookFolder(_ path: [String], window: AXUIElement, identity: OutlookWindowKey,
                                  process: NSRunningApplication) throws {
    let controls = try checkMailSurface(window)
    guard let outline = folderOutline(in: controls), let selected = axList(outline, kAXSelectedRowsAttribute).only else {
        throw Failure("The Outlook folder list is unavailable.")
    }
    let original = try folderPath(selected)
    if original == path { return }

    func currentPath() throws -> [String]? {
        guard let outline = try folderOutline(in: window),
              let current = axList(outline, kAXSelectedRowsAttribute).only else { return nil }
        return try folderPath(current)
    }
    func find(_ prefix: [String], in outline: AXUIElement) -> AXUIElement? {
        axList(outline, kAXRowsAttribute).filter { (try? folderPath($0)) == prefix }.only
    }
    let changes = OutlookFolderChanges(process: process, window: window, outline: outline)
    for length in 1...path.count {
        let prefix = Array(path.prefix(length))
        guard let row = try observeOutlookFolder(waitForChange: changes.wait, read: {
            try folderOutline(in: window).flatMap { find(prefix, in: $0) }
        }) else { throw Failure("The original Outlook folder row is unavailable.") }
        if length < path.count {
            if attribute(row, kAXDisclosingAttribute) as? Bool == false {
                _ = AXUIElementSetAttributeValue(row, kAXDisclosingAttribute as CFString, kCFBooleanTrue)
            }
        } else {
            try selectOutlookFolder(path, beforeSelection: {
                guard let liveOutline = try folderOutline(in: window),
                      let selected = axList(liveOutline, kAXSelectedRowsAttribute).only,
                      try folderPath(selected) == original,
                      axList(liveOutline, kAXRowsAttribute).contains(row),
                      try folderPath(row) == path else {
                    throw Failure("The Outlook folder selection changed during recovery.")
                }
                guard !process.isTerminated, OutlookWindowKey(window) == identity else {
                    throw Failure("The original Outlook folder's window changed.")
                }
            }, select: {
                AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
            }, selectedPath: currentPath, waitForChange: changes.wait)
        }
    }
}

private func restoreOutlookFolders(_ saved: [OutlookEntry], bindings: [OutlookEntry], process: NSRunningApplication) throws {
    guard !bindings.isEmpty else { return }
    let live = try retryTransient { try windows(process) }
    let targets = outlookFolderTargets(saved: saved, bindings: bindings, windows: live, key: OutlookWindowKey.init)
    for target in targets {
        try Task.checkCancellation()
        do { try restoreOutlookFolder(target.path, window: target.window, identity: target.key, process: process) }
        catch is CancellationError { throw CancellationError() }
        catch { print("Outlook: skipped folder restore (\(error.localizedDescription))") }
    }
}

func selectOutlookFolder(_ path: [String], beforeSelection: () throws -> Void, select: () -> Bool,
                         selectedPath: () throws -> [String]?, waitForChange: (TimeInterval) -> Bool,
                         timeout: TimeInterval = 2) throws {
    try beforeSelection()
    try Task.checkCancellation()
    guard select() else { throw Failure("The original Outlook folder could not be selected.") }
    let confirmed = try observeOutlookFolder(timeout: timeout, waitForChange: waitForChange) {
        try selectedPath() == path ? true : nil
    }
    guard confirmed == true else { throw Failure("Outlook did not confirm selecting the original folder.") }
}

struct OutlookFolderSelection {
    let prior: [String]
    let inspected: [String]

    init(current: [String], target: [String], previous: OutlookFolderSelection?) {
        if let previous, previous.inspected == current {
            prior = previous.prior
        } else {
            prior = current
        }
        inspected = target
    }
}

enum OutlookDraftFolderSurface {
    case clear, matchingInline, unavailable
}

func preferredOutlookDraftFolder<Row, Window: Hashable>(_ candidates: [Row], window: (Row) -> Window,
                                                       inspect: (Row, Bool) throws -> OutlookDraftFolderSurface) throws -> Row {
    if let only = candidates.only { return only }
    // Multiple rows in one window could represent different accounts with the same display name.
    let failure = Failure("Outlook could not identify a safe Drafts folder for the original account.")
    guard Set(candidates.map(window)).count == candidates.count else { throw failure }
    var clear: Row?
    for candidate in candidates {
        switch try inspect(candidate, clear == nil) {
        case .matchingInline: return candidate
        case .clear: if clear == nil { clear = candidate }
        case .unavailable: continue
        }
    }
    guard let clear else { throw failure }
    return clear
}

// Private to a single prepare, validate or resume phase. Message rows and
// compose data are always read live. Outlook can replace outlines on navigation.
private final class DraftNavigation {
    let process: NSRunningApplication
    private var windowsSeen = Set<AXUIElement>()
    private var outlines: [(window: AXUIElement, outline: AXUIElement)] = []
    private var folders: [String: (window: AXUIElement, row: AXUIElement)] = [:]
    private var previousRows: [[AXUIElement]] = []
    private var selections: [AXUIElement: OutlookFolderSelection] = [:]
    private(set) var preservedNewerSelection = false

    init(_ process: NSRunningApplication) { self.process = process }

    private func currentOutlines() throws -> [(window: AXUIElement, outline: AXUIElement)] {
        let live = try windows(process)
        let liveSet = Set(live)
        if liveSet != windowsSeen || outlines.isEmpty || outlines.contains(where: {
            axElement($0.outline, kAXWindowAttribute) != $0.window
        }) {
            outlines = try live.flatMap { window in
                try outlookControls(window).filter {
                    attribute($0, kAXRoleAttribute) as? String == kAXOutlineRole
                }.map { (window, $0) }
            }
            windowsSeen = liveSet
            folders.removeAll()
            previousRows.removeAll()
        }
        return outlines
    }

    private func matches(_ row: AXUIElement, account: String) throws -> Bool {
        guard let parent = axElement(row, "AXDisclosedByRow"),
              try outlookControls(row).contains(where: { axLabel($0, equals: "Drafts") }) else { return false }
        return try outlookControls(parent).contains(where: { axLabel($0, equals: account) })
    }

    func folder(for account: String, entry: OutlookEntry, allowUnloadedInline: Bool) throws
        -> (window: AXUIElement, row: AXUIElement, unloadedInline: Bool) {
        let outlines = try currentOutlines()
        let rows = outlines.map { axList($0.outline, kAXRowsAttribute) }
        if rows != previousRows {
            previousRows = rows
            folders.removeAll()
        }
        if let cached = folders[account], try matches(cached.row, account: account) { return (cached.window, cached.row, false) }
        var candidates: [(window: AXUIElement, row: AXUIElement)] = []
        for (outline, members) in zip(outlines, rows) {
            for row in members where try matches(row, account: account) {
                candidates.append((outline.window, row))
            }
        }
        // Reassess duplicate views because an inline draft can open between lookups.
        var unloadedInline = false
        let found = try preferredOutlookDraftFolder(candidates, window: { $0.window }) { candidate, needsClear in
            try Task.checkCancellation()
            let selected = attribute(candidate.row, kAXSelectedAttribute) as? Bool == true
            if !selected && !needsClear { return .unavailable }
            if (try? checkMailSurface(candidate.window)) != nil { return .clear }
            // Outlook can restore the draft itself inline. Check the exact contents
            // before routing an Open command through a different view of its Drafts.
            guard selected, attribute(candidate.window, kAXTitleAttribute) as? String == "Drafts • " + account else {
                return .unavailable
            }
            if let fields = composeText(in: candidate.window) {
                return sameCompose(entry, fields) ? .matchingInline : .unavailable
            }
            guard allowUnloadedInline, try hasComposeSubject(candidate.window, subject: entry["subject"] as? String) else {
                return .unavailable
            }
            unloadedInline = true
            return .matchingInline
        }
        if candidates.count == 1 { folders[account] = found }
        return (found.window, found.row, unloadedInline)
    }

    func willSelect(_ row: AXUIElement, in window: AXUIElement) throws {
        guard let outline = try folderOutline(in: window), let selected = axList(outline, kAXSelectedRowsAttribute).only else {
            throw Failure("Outlook could not identify the current folder.")
        }
        selections[window] = try OutlookFolderSelection(current: folderPath(selected), target: folderPath(row),
                                                        previous: selections[window])
    }

    func preservingSelection<T>(bestEffortReturn: Bool = false, _ operation: () throws -> T) throws -> T {
        selections.removeAll()
        preservedNewerSelection = false
        let result = Result { try operation() }
        do {
            for (window, selection) in selections {
                let path = selection.prior, inspected = selection.inspected
                guard inspected != path else { continue }
                let current: (AXUIElement, [String]) = try waitForOutlook(2, "Outlook could not confirm the selected folder.", window: window) {
                    guard let outline = try folderOutline(in: window),
                          let row = axList(outline, kAXSelectedRowsAttribute).only else { return nil }
                    return (outline, try folderPath(row))
                }
                // Only undo our own move. A third folder is a newer user selection.
                guard current.1 == inspected else {
                    if current.1 != path { preservedNewerSelection = true }
                    continue
                }
                guard let match = axList(current.0, kAXRowsAttribute).filter({ (try? folderPath($0)) == path }).only,
                      AXUIElementSetAttributeValue(match, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else {
                    throw Failure("Outlook could not return to the original folder.")
                }
                let _: Bool = try waitForOutlook(2, "Outlook did not finish returning to the original folder.", window: window) {
                    guard let outline = try folderOutline(in: window),
                          let row = axList(outline, kAXSelectedRowsAttribute).only else { return nil }
                    return try folderPath(row) != inspected ? true : nil
                }
            }
        } catch {
            if bestEffortReturn {
                print("Outlook: skipped returning from Drafts (\(error.localizedDescription))")
            } else {
                throw error
            }
        }
        return try result.get()
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private struct OutlookDraftRow {
    let window, table, row: AXUIElement
    let unloadedInline: Bool

    func requireSelected() throws {
        guard axList(table, kAXSelectedRowsAttribute) == [row] else {
            throw Failure("The selected Outlook draft changed during verification.")
        }
    }
}

private func openSelectedOutlookDraft(_ match: OutlookDraftRow, process: NSRunningApplication,
                                      beforeDispatch: () -> Void) throws {
    try focusOutlookWindow(match.window, process: process)
    try Task.checkCancellation()
    try match.requireSelected()

    // New Outlook can ignore synthetic Command-O. The Drafts table exposes
    // its own Open command, with a selector independent of the menu language.
    guard AXUIElementPerformAction(match.table, kAXShowMenuAction as CFString) == .success else {
        try sendOutlookCommand("o", fallbackKey: 31, window: match.window, process: process,
                               checkSelection: match.requireSelected, beforeDispatch: beforeDispatch)
        return
    }
    let menus = axList(match.table).filter { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }
    guard let menu = menus.only else { throw Failure("Outlook did not expose the selected draft’s menu.") }
    var opened = false
    defer {
        if !opened { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
    }
    let actions = axList(menu).filter { attribute($0, kAXIdentifierAttribute) as? String == "open:" }
    guard let action = actions.only, attribute(action, kAXEnabledAttribute) as? Bool == true else {
        throw Failure("Outlook did not expose a unique Open action for the selected draft.")
    }
    // Outlook's context menu can take window focus. The AX action targets
    // this table's menu directly, so only recheck the exact selected row.
    try Task.checkCancellation()
    try match.requireSelected()
    beforeDispatch()
    guard AXUIElementPerformAction(action, kAXPressAction as CFString) == .success else {
        throw Failure("Outlook did not confirm opening the selected draft.")
    }
    opened = true
}

private func draftRows(account: String, subject: String, navigation: DraftNavigation, entry: OutlookEntry,
                       allowUnloadedInline: Bool) throws -> [OutlookDraftRow] {
    let folderTitle = "Drafts • " + account
    let (window, folder, foundUnloadedInline) = try navigation.folder(for: account, entry: entry,
                                                                      allowUnloadedInline: allowUnloadedInline)
    // Outlook can show a previously confirmed draft inline without exposing its body.
    var unloadedInline = foundUnloadedInline
    if !unloadedInline {
        let folderSelected = attribute(window, kAXTitleAttribute) as? String == folderTitle &&
            attribute(folder, kAXSelectedAttribute) as? Bool == true
        let fields = folderSelected ? composeText(in: window) : nil
        if folderSelected, fields == nil, allowUnloadedInline {
            unloadedInline = try hasComposeSubject(window, subject: subject)
        }
        if !unloadedInline, fields.map({ sameCompose(entry, $0) }) != true { try checkMailSurface(window) }
    }
    if attribute(folder, kAXSelectedAttribute) as? Bool != true {
        try navigation.willSelect(folder, in: window)
        guard AXUIElementSetAttributeValue(folder, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw Failure("Outlook could not select Drafts.") }
    }
    return try waitForOutlook(6, "Outlook’s original account did not display the saved draft in its Drafts list.", window: window) {
        guard attribute(window, kAXTitleAttribute) as? String == folderTitle,
              attribute(folder, kAXSelectedAttribute) as? Bool == true else { return nil }
        let tables = try outlookControls(window).filter {
            attribute($0, kAXRoleAttribute) as? String == kAXTableRole && axLabel($0, equals: "Message List")
        }
        guard tables.count == 1 else { return nil }
        let table = tables[0]
        let recipients = [entry["toTextField"], entry["ccTextField"], entry["bccTextField"]]
            .compactMap { $0 as? String }
        let matches = try axList(table, kAXRowsAttribute).filter { row in
            try outlookControls(row).contains { cell in
                attribute(cell, kAXRoleAttribute) as? String == kAXCellRole &&
                outlookDraftCellMatches(attribute(cell, kAXDescriptionAttribute) as? String ?? "",
                                        subject: subject, recipients: recipients)
            }
        }
        guard !matches.isEmpty else { return nil }
        return matches.map { OutlookDraftRow(window: window, table: table, row: $0, unloadedInline: unloadedInline) }
    }
}

private func selectDraft(_ match: OutlookDraftRow) throws {
    if axList(match.table, kAXSelectedRowsAttribute) != [match.row] {
        guard AXUIElementSetAttributeValue(match.row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw Failure("Outlook could not select the saved draft.") }
    }
    let _: Bool = try waitForOutlook(2) {
        axList(match.table, kAXSelectedRowsAttribute) == [match.row] ? true : nil
    }
}

private func normalizedBody(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

func uniqueOutlookDraft<Row>(_ candidates: [Row], expected: String, inspect: (Row) throws -> String) throws -> Row {
    guard !candidates.isEmpty, candidates.count <= 4 else {
        throw Failure("Outlook could not narrow the matching drafts in the original account.")
    }
    var verified: Row?
    for candidate in candidates {
        try Task.checkCancellation()
        if try inspect(candidate) == expected {
            guard verified == nil else { throw Failure("More than one draft has the same captured contents.") }
            verified = candidate
        }
    }
    guard let verified else { throw Failure("No draft matches the captured contents in the original account.") }
    return verified
}

private func outlookDraftPreview(in window: AXUIElement, subject: String) throws -> String? {
    let controls = try outlookControls(window)
    if !isBlankOutlookSubject(subject) {
        guard controls.contains(where: { attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole &&
            attribute($0, kAXValueAttribute) as? String == subject }) else { return nil }
    }
    let panes = controls.filter { attribute($0, kAXRoleAttribute) as? String == "AXWebArea" &&
        axLabel($0, equals: "Reading Pane") }
    guard let pane = panes.only else { return nil }
    // Keep document order when comparing the independent, read-only mailbox copy.
    var pending = [pane], seen = Set<AXUIElement>(), text = ""
    while let element = pending.popLast() {
        guard seen.insert(element).inserted else { continue }
        guard seen.count <= 4096 else { throw Failure("Outlook's draft preview is incomplete.") }
        if attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole {
            text += " " + (attribute(element, kAXValueAttribute) as? String ?? "")
        } else { pending += axList(element).reversed() }
    }
    return normalizedBody(text)
}

struct OutlookMailboxVerificationUnsettled: LocalizedError {
    var errorDescription: String? { "Outlook did not finish in time while verifying the mailbox draft." }
}

@discardableResult
private func verifyMailboxBody(_ entry: OutlookEntry, navigation: DraftNavigation,
                               allowUnloadedInline: Bool = false) throws -> OutlookDraftRow {
    let account = try accountForDraft(entry)
    guard let subject = entry["subject"] as? String, let body = entry["bodyText"] as? String else {
        throw Failure("The open draft's body is unavailable.")
    }
    let blankSubject = isBlankOutlookSubject(subject)
    let expected = normalizedBody(body)
    // A missing subject and empty body do not identify a mailbox item.
    guard !blankSubject || !expected.isEmpty else { throw Failure("The blank draft has no identifying body text.") }
    let mayOpenVerifiedInline = !blankSubject && allowUnloadedInline && entry["verifiedInDrafts"] as? Bool == true
    let candidates = try draftRows(account: account, subject: subject, navigation: navigation, entry: entry,
                                   allowUnloadedInline: mayOpenVerifiedInline)
    if candidates.first?.unloadedInline == true, candidates.count != 1 {
        throw Failure("Outlook could not identify a unique saved draft in the selected account.")
    }
    let match: OutlookDraftRow
    if let only = candidates.only { match = only }
    else {
        guard let first = candidates.first else { throw Failure("The matching Drafts list is empty.") }
        var previous = try outlookDraftPreview(in: first.window, subject: subject)
        match = try uniqueOutlookDraft(candidates, expected: expected) { candidate in
            // A stale preview from the previous selection can share the subject.
            // Wait until its body changes before using it to disambiguate.
            try checkMailSurface(candidate.window)
            let changed = axList(candidate.table, kAXSelectedRowsAttribute) != [candidate.row]
            try selectDraft(candidate)
            let text: String = try waitForOutlook(2, "Outlook did not expose a distinct draft preview.", window: candidate.window) {
                try candidate.requireSelected()
                guard let preview = try outlookDraftPreview(in: candidate.window, subject: subject), !preview.isEmpty,
                      !changed || preview != previous else { return nil }
                return preview
            }
            previous = text
            return text
        }
    }
    var initial = observeOutlookCompose(in: match.window, includeSaveStatus: true)
    var previousBlankPreview: String?
    if match.unloadedInline || initial?.subject != nil {
        try match.requireSelected()
    } else {
        if blankSubject, axList(match.table, kAXSelectedRowsAttribute) != [match.row] {
            previousBlankPreview = try outlookDraftPreview(in: match.window, subject: subject)
        }
        try selectDraft(match)
        initial = nil
    }
    let verified: OutlookDraftRow = try waitForOutlook(9, window: match.window, deadlineError: {
        OutlookMailboxVerificationUnsettled()
    }) {
        try match.requireSelected()
        let live = initial ?? observeOutlookCompose(in: match.window, includeSaveStatus: true)
        initial = nil
        if let fields = live?.fields, sameCompose(entry, fields) {
            return live?.saved == true ? match : nil
        }
        // Outlook can replace the preview with its native inline compose after
        // the original folder lookup. Require exactly one selected mailbox row.
        if mayOpenVerifiedInline, candidates.count == 1, live?.subject == subject,
           live?.fields == nil, live?.saved == true {
            return OutlookDraftRow(window: match.window, table: match.table, row: match.row, unloadedInline: true)
        }
        guard let preview = try outlookDraftPreview(in: match.window, subject: subject),
              preview != previousBlankPreview, preview == expected else { return nil }
        return match
    }
    try verified.requireSelected()
    return verified
}

private let composeFields = ["subject", "bodyText", "from", "toTextField", "ccTextField", "bccTextField"]

func sameCompose(_ entry: [String: Any], _ fields: [String: String]) -> Bool {
    // Older checkpoints predate the native font and attachment observations.
    guard entry["attachmentOwnership"] as? String != "unknown" else { return false }
    let capturedObservations = ["fontFingerprint", "attachmentNames"].filter { entry[$0] != nil }
    return (composeFields + capturedObservations).allSatisfy { key in
        if key == "subject", let subject = entry[key] as? String { return outlookSubjectsMatch(subject, fields[key]) }
        return entry[key] as? String == fields[key]
    }
}

func checkpointEntries(_ data: Data) throws -> [OutlookEntry] {
    guard let state = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          state["version"] as? Int == 1, let entries = state["windows"] as? [OutlookEntry] else {
        throw Failure("The saved Outlook session could not be read.")
    }
    return entries
}

func beginOutlookCapture(at file: URL, monitoredCheckpoint: Data? = nil) throws -> () throws -> Void {
    let process = try requireOutlook()
    func windowKeys() throws -> [AXUIElement: OutlookWindowKey] {
        var keys: [AXUIElement: OutlookWindowKey] = [:]
        for window in try windows(process) {
            guard let key = OutlookWindowKey(window) else { throw Failure("An Outlook window could not be identified.") }
            keys[window] = key
        }
        return keys
    }
    let before = try? windows(process)
    // Scriptable items and unresolved windows can acquire a different mailbox
    // identity without changing title or geometry. Refresh them at handoff.
    let cached: (keys: [AXUIElement: OutlookWindowKey], state: [String: Any])?
    func reusable(_ state: [String: Any]) -> (keys: [AXUIElement: OutlookWindowKey], state: [String: Any])? {
        guard let before, let raw = state["windows"] as? [OutlookEntry],
              raw.allSatisfy({ $0["kind"] as? String == "mainWindow" && ($0["view"] as? String)?.isEmpty == false }),
              let keys = try? windowKeys(), Set(keys.keys) == Set(before),
              Set(keys.values).count == raw.count, keys.count == raw.count,
              Set(raw.compactMap(OutlookWindowKey.init)) == Set(keys.values) else { return nil }
        return (keys, state)
    }
    if let monitoredCheckpoint, let raw = try? JSONSerialization.jsonObject(with: monitoredCheckpoint) as? [String: Any],
       raw["version"] as? Int == 1, let entries = raw["windows"] as? [OutlookEntry],
       entries.allSatisfy({ $0["kind"] as? String == "mainWindow" }) {
        // On a mismatch, do one fresh capture at handoff instead of taking
        // another early snapshot that must be validated again.
        cached = reusable(raw)
    } else {
        cached = try reusable(outlookScript("capture", file: file))
    }
    return {
        guard !process.isTerminated else { throw Failure("Outlook closed during capture.") }
        let reuse = cached.flatMap { $0.keys == (try? windowKeys()) ? $0.state : nil }
        let state = try reuse ?? outlookScript("capture", file: file)
        let popOut = try popOutOutlookReplies(process, state: state)
        let mainWindowsOnly = (state["windows"] as? [OutlookEntry])?.allSatisfy { $0["kind"] as? String == "mainWindow" } == true
        try finishOutlookCapture(at: file, process: process, state: !popOut.attempted && mainWindowsOnly ? state : nil,
                                 failedPopOuts: popOut.failed)
    }
}

func prepareOutlookSession(at file: URL) throws {
    try beginOutlookCapture(at: file)()
}

// Record each draft independently so a failure leaves subsequent drafts eligible
// for saving. Publish the complete inventory before reporting an incomplete quit.
func saveOutlookDrafts(_ entries: inout [OutlookEntry], verify: (OutlookEntry, inout Bool) throws -> Void) throws -> Int {
    let indexes = entries.indices.filter { entries[$0]["kind"] as? String == "draftText" }
    func key(_ entry: OutlookEntry) throws -> [String] {
        let account = try accountForDraft(entry)
        let subject = entry["subject"] as? String ?? ""
        if isBlankOutlookSubject(subject) {
            return [account, "", normalizedBody(entry["bodyText"] as? String ?? "")] +
                ["toTextField", "ccTextField", "bccTextField"].map { entry[$0] as? String ?? "" }
        }
        return [account, subject]
    }
    let counts = Dictionary(grouping: indexes.compactMap { try? key(entries[$0]) }, by: { $0 }).mapValues(\.count)
    var failed = entries.filter { !["draftText", "mainWindow", "draft", "message"].contains($0["kind"] as? String ?? "") }.count
    for index in indexes {
        try Task.checkCancellation()
        let entry = entries[index]
        do {
            let account = try accountForDraft(entry)
            guard counts[try key(entry)] == 1 else {
                throw Failure("Multiple open drafts have the same recovery identity.")
            }
            guard entry["attachmentOwnership"] as? String != "unknown" else { throw Failure("Outlook could not identify the draft's attachments.") }
            var dispatched = false
            try retryTransient { try verify(entry, &dispatched) }
            entries[index]["verifiedInDrafts"] = true
            entries[index]["accountLabel"] = account
        } catch is CancellationError { throw CancellationError() }
        catch {
            entries[index]["verifiedInDrafts"] = false
            failed += 1
        }
    }
    return failed
}

private func finishOutlookCapture(at file: URL, process: NSRunningApplication, state: [String: Any]?, failedPopOuts: Int) throws {
    guard !process.isTerminated else { throw Failure("Outlook closed during capture.") }
    var entries = try inspectOutlook(process, file: file, save: true, initial: state)
    let navigation = DraftNavigation(process)
    let skipped = try navigation.preservingSelection(bestEffortReturn: true) {
        try saveOutlookDrafts(&entries) { entry, dispatched in
            let view = try composeEntryWindow(entry, process)
            if !dispatched {
                try sendOutlookCommand("s", fallbackKey: 1, window: view, process: process, beforeDispatch: { dispatched = true })
            }
            let _: Bool = try waitForOutlook {
                guard let live = observeOutlookCompose(in: view, includeSaveStatus: true),
                      live.saved, let fields = live.fields, sameCompose(entry, fields) else { return nil }
                return true
            }
            _ = try verifyMailboxBody(entry, navigation: navigation)
        }
    }
    let checkpoint: [String: Any] = ["version": 1, "windows": entries]
    try persist(JSONSerialization.data(withJSONObject: checkpoint, options: [.sortedKeys]), to: file)
    if skipped > 0 || failedPopOuts > 0 { throw Failure("Some Outlook items could not be verified for recovery.") }
}

private func comparableEntries(_ entries: [OutlookEntry]) throws -> [Data] {
    // Navigation to Drafts changes a main window's title and active folder. Geometry is a placement hint.
    try entries.map { entry in
        var content = entry
        for key in ["reason", "minimized", "bounds", "verifiedInDrafts", "accountLabel"] { content.removeValue(forKey: key) }
        if entry["kind"] as? String == "mainWindow" {
            content.removeValue(forKey: "title")
            content.removeValue(forKey: "folderPath")
        }
        return try JSONSerialization.data(withJSONObject: content, options: [.sortedKeys])
    }.sorted { $0.lexicographicallyPrecedes($1) }
}

func verifyOutlookDraftsBeforeQuit(_ saved: [OutlookEntry], verifyMailbox: (OutlookEntry) throws -> Void) throws {
    for entry in saved where entry["kind"] as? String == "draftText" {
        try Task.checkCancellation()
        guard entry["verifiedInDrafts"] as? Bool == true,
              try accountForDraft(entry) == entry["accountLabel"] as? String else {
            throw Failure("The open Outlook draft has not been verified in its account's Drafts.")
        }
        try verifyMailbox(entry)
    }
}

@discardableResult
func validateOutlookBeforeQuit<View: Hashable>(saved: [OutlookEntry],
                               preserveSelection: (() throws -> Void) throws -> Void = { try $0() },
                               verifyMailbox: (OutlookEntry) throws -> Void,
                               inspectLive: () throws -> (entries: [OutlookEntry], windows: [View]),
                               currentWindows: @escaping () throws -> [View],
                               isDraftSaved: (OutlookEntry, [View]) throws -> Bool,
                               recheckContents: @escaping ([OutlookEntry], [View]) throws -> Void,
                               writeFinal: ([OutlookEntry]) throws -> Void) throws -> () throws -> Void {
    if saved.contains(where: { $0["kind"] as? String == "draftText" }) {
        try withoutActuallyEscaping(verifyMailbox) { check in
            try preserveSelection {
                try verifyOutlookDraftsBeforeQuit(saved, verifyMailbox: check)
            }
        }
    }
    let live = try inspectLive()
    let final = try finalOutlookEntries(saved: saved, live: live.entries)
    for entry in live.entries where entry["kind"] as? String == "draftText" {
        guard try isDraftSaved(entry, live.windows) else { throw Failure("Outlook is still saving a draft.") }
    }
    try Task.checkCancellation()
    let expectedWindows = live.windows
    let verifyWindows = { try verifyUnchangedOutlookWindows(initial: expectedWindows, current: currentWindows()) }
    try verifyWindows()
    try writeFinal(final)
    // The durable write can block while an existing window remains editable.
    return {
        try Task.checkCancellation()
        try recheckContents(live.entries, expectedWindows)
        try verifyWindows()
    }
}

func validateOutlookBeforeQuit(at file: URL) throws -> () throws -> Void {
    let process = try requireOutlook(), saved = try checkpointEntries(Data(contentsOf: file))
    let navigation = DraftNavigation(process)
    var windowIndex: [OutlookWindowKey: [AXUIElement]] = [:]
    var savedStatus: [AXUIElement: Bool] = [:]
    func capturedWindow(_ entry: OutlookEntry) throws -> AXUIElement {
        guard let key = OutlookWindowKey(entry), let window = windowIndex[key]?.only else {
            throw Failure("An Outlook window changed before quit.")
        }
        return window
    }
    return try validateOutlookBeforeQuit(
        saved: saved,
        preserveSelection: { try navigation.preservingSelection($0) },
        verifyMailbox: { _ = try verifyMailboxBody($0, navigation: navigation) },
        inspectLive: {
            let initial = try outlookScript("capture", file: file)
            let views = try windows(process).map { (view: $0, key: OutlookWindowKey($0)) }
            let entries = try inspectOutlook(process, file: file, save: false, initial: initial, preRead: views,
                                             onSaveStatus: { savedStatus[$0] = $1 })
            for (view, key) in views {
                if let key { windowIndex[key, default: []].append(view) }
            }
            return (entries, views.map(\.view))
        },
        currentWindows: { try windows(process) },
        isDraftSaved: { entry, _ in try savedStatus[capturedWindow(entry)] == true },
        recheckContents: { entries, _ in
            let scriptableDrafts = entries.filter { $0["kind"] as? String == "draft" }
            if !scriptableDrafts.isEmpty {
                guard let fresh = try outlookScript("capture", file: file)["windows"] as? [OutlookEntry],
                      try comparableEntries(fresh.filter { $0["kind"] as? String == "draft" }) == comparableEntries(scriptableDrafts) else {
                    throw Failure("An Outlook draft changed after it was captured.")
                }
            }
            for entry in entries {
                let kind = entry["kind"] as? String
                guard kind == "draftText" || kind == "mainWindow" else { continue }
                let window = try capturedWindow(entry)
                if kind == "draftText" {
                    let live = observeOutlookCompose(in: window, includeSaveStatus: true)
                    try verifyOutlookDraftUnchanged(entry, fields: live?.fields)
                    guard live?.saved == true else { throw Failure("Outlook is still saving a draft.") }
                } else {
                    let controls = try checkMailSurface(window)
                    if let prior = entry["folderPath"] as? [String] {
                        guard let outline = folderOutline(in: controls),
                              let row = axList(outline, kAXSelectedRowsAttribute).only,
                              try folderPath(row) == prior else {
                            throw Failure("The Outlook folder selection changed before quit.")
                        }
                    }
                }
            }
        },
        writeFinal: { final in
            try persist(JSONSerialization.data(withJSONObject: ["version": 1, "windows": final], options: [.sortedKeys]), to: file)
        }
    )
}

func verifyOutlookDraftUnchanged(_ entry: OutlookEntry, fields: [String: String]?) throws {
    guard let fields, sameCompose(entry, fields) else {
        throw Failure("An Outlook draft changed after it was captured.")
    }
}

// Keep verified draft receipts and their indices. Main windows carry the latest
// folder and title after mailbox verification has restored the user's selections.
func finalOutlookEntries(saved: [OutlookEntry], live: [OutlookEntry]) throws -> [OutlookEntry] {
    guard try comparableEntries(live) == comparableEntries(saved) else {
        throw Failure("The Outlook windows or draft contents changed after capture.")
    }
    let current = live.filter { $0["kind"] as? String == "mainWindow" }
    for prior in saved where prior["folderPath"] is [String] {
        let candidates = current.filter { $0["view"] as? String == prior["view"] as? String }
        guard candidates.allSatisfy({ $0["folderPath"] is [String] }) else { throw Failure("Outlook could not verify its final folder.") }
    }
    var mainWindows = current.makeIterator()
    return saved.map { $0["kind"] as? String == "mainWindow" ? mainWindows.next() ?? $0 : $0 }
}

// A partial restore may already have opened one draft when another was unavailable.
// Only the same verified native window in the same process launch can reuse later edits.
struct OutlookRestoreProgress: Codable {
    let checkpointHash: String
    var windows: [Int: LiveWindow] = [:]

    func recognizes(index: Int, hash: String, window: LiveWindow?) -> Bool {
        guard checkpointHash == hash, let window else { return false }
        return windows[index] == window
    }
}

private func restoreNativeDraft(_ entry: OutlookEntry, _ process: NSRunningApplication,
                                index: Int, hash: String, progress: OutlookRestoreProgress, navigation: DraftNavigation,
                                siblings: [OutlookEntry], metrics: RecoveryMetrics?,
                                didRequestOpen: inout Bool) throws -> LiveWindow {
    let from = try accountForDraft(entry)
    let blankSubject = (entry["subject"] as? String).map(isBlankOutlookSubject) == true
    guard entry["attachmentOwnership"] as? String != "unknown" else { throw Failure("Outlook attachment ownership is ambiguous.") }
    guard entry["verifiedInDrafts"] as? Bool != true || entry["accountLabel"] as? String == from,
          let title = entry["title"] as? String else { throw Failure("The draft recovery identity is incomplete.") }
    let baseline = try windows(process)
    let live = baseline.filter { view in
        if entry["inline"] as? Bool == true {
            return composeText(in: view).map { sameCompose(entry, $0) } == true
        }
        return attribute(view, kAXTitleAttribute) as? String == title
    }
    guard let launch = process.launchDate else { throw Failure("Outlook has no current launch identity.") }
    var existing: [AXUIElement] = []
    for view in live {
        guard let fields = composeText(in: view) else {
            throw Failure("An Outlook compose with the same title could not be identified.")
        }
        if fields["subject"] == entry["subject"] as? String, fields["from"] == entry["from"] as? String,
           progress.checkpointHash == hash, progress.windows[index] != nil,
           let identity = windowNumber(view, process: process, launch: launch),
           progress.recognizes(index: index, hash: hash, window: identity) { return identity }
        if sameCompose(entry, fields) { existing.append(view) }
        else if !blankSubject,
                !siblings.contains(where: { sameCompose($0, fields) }) {
            throw Failure("An Outlook compose with the same title has different contents.")
        }
    }
    guard existing.count <= 1 else { throw Failure("Outlook could not identify one compose window in this launch.") }
    // A user can open an unrelated compose window before Resume. Its title and
    // contents alone do not establish a unique match in the account's Drafts.
    return try reopenMailboxDraft(entry, navigation: navigation, existing: existing.only, baseline: Set(baseline),
                                  launch: launch, metrics: metrics, didRequestOpen: &didRequestOpen)
}

private func reopenMailboxDraft(_ entry: OutlookEntry, navigation: DraftNavigation, existing: AXUIElement?,
                                baseline: Set<AXUIElement>, launch: Date, metrics: RecoveryMetrics?,
                                didRequestOpen: inout Bool) throws -> LiveWindow {
    let process = navigation.process
    let match: OutlookDraftRow
    do {
        let started = ContinuousClock.now
        defer { metrics?.add(\.confirmation, since: started) }
        match = try verifyMailboxBody(entry, navigation: navigation, allowUnloadedInline: existing == nil && !didRequestOpen)
    }
    let compose: AXUIElement
    var focusedByPopOut = false
    if let existing {
        compose = existing
    } else if !didRequestOpen, match.unloadedInline || composeText(in: match.window).map({ sameCompose(entry, $0) }) == true {
        let started = ContinuousClock.now
        defer { metrics?.add(\.dispatch, since: started) }
        compose = try popOutDraft(in: match.window, process: process, restoring: entry,
                                  allowUnloaded: match.unloadedInline) {
            try match.requireSelected()
            didRequestOpen = true
        }
        focusedByPopOut = true
    } else {
        var confirmationStarted = ContinuousClock.now
        defer { metrics?.add(\.confirmation, since: confirmationStarted) }
        // An earlier attempt may have dispatched the Open before losing its reply.
        let needsOpen = !didRequestOpen
        var requestedOpen = didRequestOpen
        defer { didRequestOpen = requestedOpen }
        let blankSubject = (entry["subject"] as? String).map(isBlankOutlookSubject) == true
        let open: (() throws -> Void)? = needsOpen ? {
            let dispatchStarted = ContinuousClock.now
            defer {
                metrics?.add(\.dispatch, since: dispatchStarted)
                confirmationStarted = .now
            }
            try openSelectedOutlookDraft(match, process: process) { requestedOpen = true }
        } : nil
        compose = try waitForOutlook(9, "Outlook could not identify the reopened compose window.", dispatch: open) {
            let candidates = try windows(process).filter { view in
                if needsOpen && baseline.contains(view) { return false }
                if !blankSubject, entry["inline"] as? Bool != true,
                   attribute(view, kAXTitleAttribute) as? String != entry["title"] as? String { return false }
                return true
            }
            // WebKit may not expose the body until its compose window has focus.
            // On a retry only accept a fully matching window if we lack its pre-open inventory.
            return try candidates.filter { view in
                if needsOpen { return try hasComposeSubject(view, subject: entry["subject"] as? String) }
                return composeText(in: view).map { sameCompose(entry, $0) } == true
            }.only
        }
    }
    let identity: LiveWindow
    do {
        let started = ContinuousClock.now
        defer { metrics?.add(\.confirmation, since: started) }
        if !focusedByPopOut { try focusOutlookWindow(compose, process: process) }
        let _: Bool = try waitForOutlook(9, "Outlook could not verify the reopened editable draft.", window: compose) {
            guard let fields = composeText(in: compose), sameCompose(entry, fields) else { return nil }
            return true
        }
        // Capture native window identity before place() potentially minimizes the window.
        identity = try waitForOutlook(3, "Outlook reopened the draft but could not identify its native window for retry.", window: compose) {
            windowNumber(compose, process: process, launch: launch)
        }
    }
    if let bounds = entry["bounds"] as? [String: Double], let x = bounds["x"], let y = bounds["y"],
       let w = bounds["width"], let h = bounds["height"] {
        let started = ContinuousClock.now
        defer { metrics?.add(\.layout, since: started) }
        try? place(compose, Window(position: .init(x: x, y: y), size: .init(width: w, height: h),
                                   minimized: entry["minimized"] as? Bool))
    }
    return identity
}

struct OutlookWindowRecovery {
    let skipped: Int
    let folders: [OutlookEntry]
}

func planOutlookWindowRecovery(_ entries: [OutlookEntry],
                               waitForWindow: () throws -> Void,
                               automation: () async throws -> AutomationAccess,
                               scripted: () throws -> OutlookWindowRecovery,
                               accessibility: () throws -> OutlookWindowRecovery) async throws -> OutlookWindowRecovery {
    try Task.checkCancellation()
    if !entries.isEmpty { try waitForWindow() }
    guard entries.contains(where: { $0["kind"] as? String != "draftText" }) else {
        return OutlookWindowRecovery(skipped: 0, folders: [])
    }
    let access = try await automation()
    try Task.checkCancellation()
    if access == .closed { throw Failure("Outlook closed during recovery.") }
    if access == .allowed { return try scripted() }
    // Outlook's AX compose and sidebar are independent of Apple Events. A
    // silent probe can remain blocked even while those windows are responsive.
    let recovery = try accessibility()
    if recovery.skipped > 0 {
        print("Outlook: some windows require Automation (\(access.label)).")
    }
    return recovery
}

func matchAccessibleOutlookWindows<View>(saved: [OutlookEntry], windows: [View],
                                         key: (View) -> OutlookWindowKey?) -> [(index: Int, window: View, live: OutlookWindowKey)] {
    let requested = saved.enumerated().compactMap { index, entry -> (Int, OutlookWindowKey)? in
        guard entry["kind"] as? String == "mainWindow", let identity = OutlookWindowKey(entry) else { return nil }
        return (index, identity)
    }
    let available = windows.enumerated().compactMap { index, window in key(window).map { (index, window, $0) } }
    var used = Set<Int>()
    var restored = Set<Int>()
    var matches: [(Int, View, OutlookWindowKey)] = []
    for (index, identity) in requested {
        if let (offset, window, live) = available.first(where: { !used.contains($0.0) && $0.2 == identity }) {
            used.insert(offset)
            restored.insert(index)
            matches.append((index, window, live))
        }
    }
    let pending = requested.filter { !restored.contains($0.0) }
    for (index, identity) in pending {
        // A unique title can recover a moved mail window. The caller also
        // checks its sidebar before changing the frame.
        guard saved[index]["view"] as? String == "mail view",
              pending.filter({ $0.1.title == identity.title }).count == 1,
              let (offset, window, live) = available.filter({ !used.contains($0.0) && $0.2.title == identity.title }).only
        else { continue }
        used.insert(offset)
        matches.append((index, window, live))
    }
    return matches
}

private func recoverAccessibleOutlookWindows(_ entries: [OutlookEntry], process: NSRunningApplication) throws -> OutlookWindowRecovery {
    let requested = entries.filter { $0["kind"] as? String != "draftText" }.count
    let views: [AXUIElement]
    do { views = try retryTransient { try windows(process) } }
    catch is CancellationError { throw CancellationError() }
    catch { return OutlookWindowRecovery(skipped: requested, folders: []) }
    let matches = matchAccessibleOutlookWindows(saved: entries, windows: views, key: OutlookWindowKey.init)
    var recovered = 0
    var folders: [OutlookEntry] = []
    for (index, window, original) in matches {
        try Task.checkCancellation()
        guard let saved = OutlookWindowKey(entries[index]) else { continue }
        var current = original
        if saved != original {
            guard !process.isTerminated, (try? folderOutline(in: window)) != nil,
                  OutlookWindowKey(window) == original else { continue }
            do {
                try place(window, Window(position: .init(x: saved.x, y: saved.y),
                                         size: .init(width: saved.width, height: saved.height)))
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
            guard let placed = OutlookWindowKey(window), placed == saved else { continue }
            current = placed
        }
        recovered += 1
        if entries[index]["folderPath"] is [String] {
            folders.append(["index": index, "title": current.title,
                            "bounds": ["x": current.x, "y": current.y, "width": current.width, "height": current.height]])
        }
    }
    return OutlookWindowRecovery(skipped: requested - recovered, folders: folders)
}

func restoreOutlookSession(from file: URL, metrics: RecoveryMetrics? = nil,
                           onDraftSkip: @escaping (Int, Error) -> Void = { _, _ in }) async throws {
    let restore = try await beginOutlookRestore(from: file, metrics: metrics, onDraftSkip: onDraftSkip)
    let skipped = try await restore.finish()
    if skipped > 0 { throw RecoveryItemsSkipped(count: skipped) }
}

func beginOutlookRestore(from file: URL, capturedProcess: NSRunningApplication? = nil,
                         metrics: RecoveryMetrics? = nil,
                         onDraftSkip: @escaping (Int, Error) -> Void = { _, _ in }) async throws -> HostOperation<Int> {
    let checkpoint = try Data(contentsOf: file)
    let entries = try checkpointEntries(checkpoint)
    let setup = await MainActor.run { AutomationSetup() }
    let pid: pid_t
    if let capturedProcess, capturedProcess.isFinishedLaunching, capturedProcess.launchDate != nil {
        pid = capturedProcess.processIdentifier
    } else {
        pid = try await setup.prepareRunningHost(.outlook, capturedPID: capturedProcess?.processIdentifier)
    }
    let process = try requireOutlook()
    guard process.processIdentifier == pid else { throw Failure("Outlook relaunched before recovery.") }
    if entries.isEmpty { return .finished(0) }
    let recovery = try await planOutlookWindowRecovery(entries, waitForWindow: {
        let _: Bool = try waitForOutlook(15) {
            guard let views = try? windows(process), !views.isEmpty else { return nil }
            return true
        }
    }, automation: {
        let access = await setup.probe(pid, false)
        guard !process.isTerminated else { return .closed }
        return access
    }, scripted: {
        let started = ContinuousClock.now
        defer { metrics?.add(\.dispatch, since: started) }
        let result = try outlookScript("planned-restore", file: file)
        return OutlookWindowRecovery(skipped: result["skipped"] as? Int ?? 1, folders: result["folders"] as? [OutlookEntry] ?? [])
    }, accessibility: {
        guard !process.isTerminated else { throw Failure("Outlook closed during recovery.") }
        return try recoverAccessibleOutlookWindows(entries, process: process)
    })
    func finish() throws -> Int {
        try finishOutlookRestore(from: file, process: process, checkpoint: checkpoint, entries: entries,
                                 skippedViews: recovery.skipped, folderBindings: recovery.folders,
                                 metrics: metrics, onDraftSkip: onDraftSkip)
    }
    if entries.contains(where: { $0["kind"] as? String == "draftText" }) {
        return .foreground { try finish() }
    }
    return .finished(try finish())
}

// Publish each verified window immediately for interruption recovery, then
// durably commit the batch before reporting completion (including partial runs).
func restoreOutlookDrafts(_ entries: [OutlookEntry], progressURL: URL, hash: String,
                          restore: (Int, OutlookEntry, OutlookRestoreProgress, inout Bool) throws -> LiveWindow,
                          onDraftSkip: (Int, Error) -> Void, flush: (Data, URL) throws -> Void = persist,
                          metrics: RecoveryMetrics? = nil) throws -> Int {
    let previousBytes = try? Data(contentsOf: progressURL)
    let previous = previousBytes.flatMap { try? JSONDecoder().decode(OutlookRestoreProgress.self, from: $0) }
    var progress = OutlookRestoreProgress(checkpointHash: hash)
    var published: Data?
    if let previous, previous.checkpointHash == hash {
        progress = previous
        published = previousBytes
    }
    var skipped = 0
    let result = Result {
        for (index, entry) in entries.enumerated() where entry["kind"] as? String == "draftText" {
            try Task.checkCancellation()
            do {
                var didRequestOpen = false
                var attempted = false
                let identity = try retryTransient(retryAfterWait: {
                    !didRequestOpen && entry["verifiedInDrafts"] as? Bool == true && $0 is OutlookMailboxVerificationUnsettled
                }) {
                    if attempted { metrics?.retried() }
                    attempted = true
                    return try restore(index, entry, progress, &didRequestOpen)
                }
                if progress.windows[index] != identity {
                    var next = progress
                    next.windows[index] = identity
                    let bytes = try JSONEncoder().encode(next)
                    try bytes.write(to: progressURL, options: .atomic)
                    progress = next
                    published = bytes
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                skipped += 1
                onDraftSkip(index, error)
            }
        }
    }
    // A previous attempt may have published these identities but failed its
    // final flush. Reusing its receipts must also pass the durability barrier.
    if let published { try flush(published, progressURL) }
    try result.get()
    return skipped
}

private func finishOutlookRestore(from file: URL, process: NSRunningApplication, checkpoint: Data,
                                  entries: [OutlookEntry], skippedViews: Int, folderBindings: [OutlookEntry],
                                  metrics: RecoveryMetrics?, onDraftSkip: (Int, Error) -> Void) throws -> Int {
    guard !process.isTerminated else { throw Failure("Outlook closed during recovery.") }
    let progressURL = file.appendingPathExtension("progress.json")
    let hash = Data(SHA256.hash(data: checkpoint)).base64EncodedString()
    let navigation = DraftNavigation(process)
    let skipped = try navigation.preservingSelection(bestEffortReturn: true) {
        try restoreOutlookDrafts(entries, progressURL: progressURL, hash: hash, restore: { index, entry, progress, didRequestOpen in
            let siblings = entries.enumerated().compactMap { otherIndex, other in
                otherIndex != index && other["kind"] as? String == "draftText" &&
                    other["title"] as? String == entry["title"] as? String ? other : nil
            }
            return try restoreNativeDraft(entry, process, index: index, hash: hash, progress: progress,
                                          navigation: navigation, siblings: siblings, metrics: metrics, didRequestOpen: &didRequestOpen)
        }, onDraftSkip: { index, error in
            let entry = entries[index]
            if let subject = entry["subject"] as? String, isBlankOutlookSubject(subject),
               let body = entry["bodyText"] as? String, !normalizedBody(body).isEmpty {
                do {
                    let recovered = try recoverOutlookDraftText(entry, index: index, from: file, preserveVersions: true)
                    print("Outlook: saved the captured draft text to \(recovered.path)")
                } catch { print("Outlook: draft text remains in the checkpoint.") }
            }
            onDraftSkip(index, error)
        }, metrics: metrics)
    } + skippedViews
    // Folder restoration is best-effort: do not fail the Outlook session if a sidebar row changed.
    if !navigation.preservedNewerSelection {
        do { try restoreOutlookFolders(entries, bindings: folderBindings, process: process) }
        catch is CancellationError { throw CancellationError() }
        catch { print("Outlook: skipped folder restore (\(error.localizedDescription))") }
    }
    return skipped
}
