import AppKit
import ApplicationServices
import CryptoKit

private typealias OutlookEntry = [String: Any]

// A Mac menu tracking loop can keep Outlook responsive to Accessibility while its
// Apple event queue waits indefinitely. Stop only our osascript child on expiry.
func runOutlookAutomation(_ process: Process, timeout: DispatchTimeInterval) throws -> Data {
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let deadline = DispatchSource.makeTimerSource()
    deadline.setEventHandler {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    deadline.schedule(deadline: .now() + timeout)
    deadline.resume()
    defer { deadline.cancel() }
    // Drain while the helper runs: a rich message can exceed the pipe's capacity.
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL {
        throw Failure("Outlook automation did not finish in time. Close any open Outlook menu or dialog and retry.")
    }
    guard process.terminationStatus == 0 else { throw Failure("Outlook did not complete window automation.") }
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
    guard let result = try JSONSerialization.jsonObject(with: outlookScriptBytes(operation, file: file)) as? [String: Any] else {
        throw Failure("Outlook did not complete window automation.")
    }
    return result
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
            pending += axList(view)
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

private func waitForOutlook<T>(_ seconds: Double = 5, _ failure: String = "Outlook did not confirm the requested window or draft.", _ read: () throws -> T?) throws -> T {
    let end = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if let value = try read() { return value }
        Thread.sleep(forTimeInterval: 0.15)
    } while ProcessInfo.processInfo.systemUptime < end
    throw Failure(failure)
}

private func requireOutlook() throws -> NSRunningApplication {
    guard AXIsProcessTrusted(), let process = Office.outlook.running, !process.isTerminated else {
        throw Failure("Outlook and Accessibility access are required.")
    }
    return process
}

private func composeEntryWindow(_ entry: OutlookEntry, _ process: NSRunningApplication) throws -> AXUIElement {
    guard let key = OutlookWindowKey(entry) else { throw Failure("Outlook compose window is unidentified.") }
    let matches = try windows(process).filter { OutlookWindowKey($0) == key }
    guard matches.count == 1 else { throw Failure("Outlook compose window changed during capture.") }
    return matches[0]
}

private func checkMailSurface(_ window: AXUIElement) throws {
    let controls = try outlookControls(window)
    if controls.contains(where: { control in
        let id = attribute(control, kAXIdentifierAttribute) as? String
        let role = attribute(control, kAXRoleAttribute) as? String
        return id == "toTextField" || id == "subjectTextField" || role == kAXSheetRole ||
            (role == kAXButtonRole && axLabel(control, equals: "Send"))
    }) { throw Failure("An inline draft or dialog is open. Outlook kept it open.") }
}

// The main window's compose controls can represent an inline reply. Ask Outlook itself
// to move that editor to a window before capturing. Only its own pop-out button is used.
private func popOutOutlookReplies(_ process: NSRunningApplication, state: [String: Any]) throws -> [String: Any]? {
    var changed = false
    guard let entries = state["windows"] as? [OutlookEntry] else { throw Failure("Outlook could not list its main views.") }
    for entry in entries where entry["kind"] as? String == "mainWindow" && entry["view"] as? String == "mail view" {
        let main = try composeEntryWindow(entry, process)
        let controls = try outlookControls(main)
        let hasSend = controls.contains { attribute($0, kAXRoleAttribute) as? String == kAXButtonRole &&
            axLabel($0, equals: "Send") }
        guard hasSend else { continue }
        _ = try popOutDraft(in: main, process: process)
        changed = true
    }
    return changed ? nil : state
}

private func popOutDraft(in main: AXUIElement, process: NSRunningApplication) throws -> AXUIElement {
    guard let fields = composeText(in: main) else { throw Failure("The inline Outlook editor could not be identified.") }
    let controls = try outlookControls(main)
    let actions = controls.filter { button in
        attribute(button, kAXRoleAttribute) as? String == kAXButtonRole &&
        attribute(button, kAXIdentifierAttribute) as? String == "fullMessageComposeButton" &&
        axLabel(button, equals: "Continue message in a separate window")
    }
    let previous = Set(try windows(process))
    guard let button = actions.only, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
        throw Failure("The inline reply remains open. Outlook did not expose its pop-out action.")
    }
    let draft: AXUIElement = try waitForOutlook(6, "Outlook did not expose the separate draft window.") {
        let added = try windows(process).filter { !previous.contains($0) }
        guard let draft = added.only, try hasComposeSubject(draft, subject: fields["subject"]) else { return nil }
        return draft
    }
    // On cold launch the detached WebKit editor can have zero AX children while
    // behind another Office app. Its subject field is available before its body.
    try focusOutlookWindow(draft, process: process)
    let _: Bool = try waitForOutlook(6, "Outlook did not finish opening the same inline reply in a separate window.") {
        guard composeText(in: draft) == fields, (try? checkMailSurface(main)) != nil else { return nil }
        return true
    }
    return draft
}

private func hasComposeSubject(_ window: AXUIElement, subject: String?) throws -> Bool {
    guard let subject else { return false }
    let fields = try outlookControls(window).filter { attribute($0, kAXIdentifierAttribute) as? String == "subjectTextField" }
    return fields.only.flatMap { attribute($0, kAXValueAttribute) as? String } == subject
}

private func inspectOutlook(_ process: NSRunningApplication, file: URL, save: Bool, initial: [String: Any]? = nil,
                            automatic: Bool = false) throws -> [OutlookEntry] {
    let result = try initial ?? outlookScript(save ? "prepare" : "capture", file: file)
    guard let entries = result["windows"] as? [OutlookEntry] else { throw Failure("Incomplete Outlook inventory.") }
    var enriched = captureOutlookDraftText(entries, process: process)
    let views = try windows(process)
    // Match in both directions so a closed window cannot survive in the checkpoint.
    var matched = Set<Int>()
    var inlineDrafts: [OutlookEntry] = []
    for view in views {
        guard let key = OutlookWindowKey(view), key.width > 0, key.height > 0 else {
            if automatic { continue }
            throw Failure("An Outlook window could not be identified.")
        }
        let matches = enriched.indices.filter { index in
            let entry = enriched[index]
            if let captured = OutlookWindowKey(entry) { return key == captured }
            // Scriptable message windows carry their item IDs and geometry.
            guard ["draft", "message"].contains(entry["kind"] as? String ?? ""),
                  let bounds = entry["bounds"] as? [String: Double] else { return false }
            return [key.x, key.y, key.width, key.height] == ["x", "y", "width", "height"].compactMap { bounds[$0] }
        }
        guard let index = matches.only, matched.insert(index).inserted else {
            if automatic { continue }
            throw Failure("An Outlook window changed or was not inventoried.")
        }
        if enriched[index]["kind"] as? String == "mainWindow" {
            if automatic {
                if let fields = composeText(in: view), let subject = fields["subject"] {
                    // Leave an inline reply where the user is editing it. Reopen the
                    // native mailbox draft after Outlook has saved it on ordinary quit.
                    var draft: OutlookEntry = ["kind": "draftText", "title": subject, "inline": true]
                    draft.merge(fields) { _, value in value }
                    inlineDrafts.append(draft)
                }
            } else { try checkMailSurface(view) }
            if enriched[index]["view"] as? String == "mail view",
               let outline = try folderOutline(in: view), let row = axList(outline, kAXSelectedRowsAttribute).only {
                enriched[index]["folderPath"] = try folderPath(row)
            }
        }
    }
    if automatic {
        return enriched.enumerated().compactMap { index, entry in
            guard matched.contains(index), ["mainWindow", "draft", "message", "draftText"].contains(entry["kind"] as? String ?? "")
            else { return nil }
            return entry
        } + inlineDrafts
    }
    guard matched.count == enriched.count else { throw Failure("An Outlook window closed during inventory.") }
    guard enriched.allSatisfy({ ["mainWindow", "draft", "message", "draftText"].contains($0["kind"] as? String ?? "") })
    else { throw Failure("An Outlook window could not be protected and remains open.") }
    return enriched
}

@MainActor
func captureAutomaticOutlook(_ process: NSRunningApplication, file: URL) async throws -> Data? {
    let access = await AutomationSetup().probe(process.processIdentifier, false)
    guard access == .allowed else { throw Failure("Outlook Automation: \(access.label)") }
    let data = try await Task.detached { try outlookScriptBytes("automatic-capture", file: file) }.value
    try Task.checkCancellation()
    guard !process.isTerminated, let initial = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw Failure("Outlook closed during background capture")
    }
    let entries = try inspectOutlook(process, file: file, save: false, initial: initial, automatic: true)
    return entries.isEmpty ? nil : try JSONSerialization.data(withJSONObject: ["version": 1, "windows": entries], options: [.sortedKeys])
}

private func focusOutlookWindow(_ window: AXUIElement, process: NSRunningApplication) throws {
    let app = AXUIElementCreateApplication(process.processIdentifier)
    guard !process.isTerminated else { throw Failure("Outlook closed during recovery.") }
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

private func sendOutlookCommand(_ key: CGKeyCode, window: AXUIElement, process: NSRunningApplication,
                                checkSelection: () throws -> Void = {}) throws {
    try focusOutlookWindow(window, process: process)
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
        throw Failure("The Outlook keyboard command is unavailable.")
    }
    try checkSelection()
    for event in [down, up] {
        event.flags = .maskCommand
        event.postToPid(process.processIdentifier)
    }
}

private func draftSaved(_ view: AXUIElement) throws -> Bool {
    let controls = try outlookControls(view)
    var saved = false
    for element in controls {
        let role = attribute(element, kAXRoleAttribute) as? String
        guard role == kAXStaticTextRole || role == kAXProgressIndicatorRole else { continue }
        let labels = [kAXDescriptionAttribute, kAXValueAttribute].compactMap { attribute(element, $0) as? String }
        if role == kAXProgressIndicatorRole ||
            labels.contains(where: { $0.hasPrefix("Uploading") || $0.hasPrefix("Saving draft") || $0.hasPrefix("Draft saving") }) {
            return false
        }
        if labels.contains(where: { $0.hasPrefix("Draft saved") }) { saved = true }
    }
    return saved
}

private func accountForDraft(_ entry: OutlookEntry) throws -> String {
    guard let title = entry["title"] as? String, let subject = entry["subject"] as? String,
          !subject.isEmpty, !subject.contains("\n"), title.hasPrefix(subject + " • ") else {
        throw Failure("Outlook could not identify the account and subject of an open draft.")
    }
    let account = String(title.dropFirst((subject + " • ").count))
    guard !account.isEmpty else { throw Failure("The Outlook draft account is unknown.") }
    return account
}

// Outlook exposes the Drafts outline row's account via AXDisclosedByRow. Its message cell
// describes the correspondent, subject and display time, separated by commas and spacing.
func outlookDraftCellMatches(_ description: String, subject: String) -> Bool {
    guard !subject.isEmpty, let senderEnd = description.range(of: ", "),
          let suffix = description.range(of: ",     ", options: .backwards,
                                        range: senderEnd.upperBound..<description.endIndex) else { return false }
    // The final column may be blank. Strip it before extracting the time column.
    let content = description[..<suffix.lowerBound]
    let lastBoundary = content.range(of: ",     ", options: .backwards,
                                     range: senderEnd.upperBound..<content.endIndex)
    let subjectEnd = lastBoundary?.lowerBound ?? suffix.lowerBound
    return description[senderEnd.upperBound..<subjectEnd] == subject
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

private func folderOutline(in window: AXUIElement) throws -> AXUIElement? {
    try outlookControls(window).filter { attribute($0, kAXRoleAttribute) as? String == kAXOutlineRole &&
        !axList($0, kAXSelectedRowsAttribute).isEmpty }.only
}

private func restoreOutlookFolders(_ saved: [OutlookEntry], file: URL, process: NSRunningApplication) throws {
    let folders = saved.filter { $0["folderPath"] is [String] }
    guard !folders.isEmpty else { return }
    let live = try outlookScript("capture", file: file)["windows"] as? [OutlookEntry] ?? []
    for entry in folders {
        guard let path = entry["folderPath"] as? [String], !path.isEmpty,
              let main = live.filter({ $0["kind"] as? String == "mainWindow" &&
                  $0["view"] as? String == entry["view"] as? String }).only else {
            throw Failure("The original Outlook folder's window is ambiguous.")
        }
        let window = try composeEntryWindow(main, process)
        try checkMailSurface(window)
        guard let outline = try folderOutline(in: window) else { throw Failure("The Outlook folder list is unavailable.") }
        if let current = axList(outline, kAXSelectedRowsAttribute).only, try folderPath(current) == path { continue }
        for length in 1...path.count {
            let prefix = Array(path.prefix(length))
            let row: AXUIElement = try waitForOutlook(2) {
                try axList(outline, kAXRowsAttribute).filter { try folderPath($0) == prefix }.only
            }
            if length < path.count {
                if attribute(row, kAXDisclosingAttribute) as? Bool == false {
                    _ = AXUIElementSetAttributeValue(row, kAXDisclosingAttribute as CFString, kCFBooleanTrue)
                }
            } else {
                guard AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else {
                    throw Failure("The original Outlook folder could not be selected.")
                }
            }
        }
    }
}

// Private to a single prepare, validate or resume phase. Message rows and
// compose data are always read live. Outlook can replace outlines on navigation.
private final class DraftNavigation {
    let process: NSRunningApplication
    private var windowsSeen = Set<AXUIElement>()
    private var outlines: [(window: AXUIElement, outline: AXUIElement)] = []
    private var folders: [String: (window: AXUIElement, row: AXUIElement)] = [:]
    private var previousRows: [[AXUIElement]] = []

    init(_ process: NSRunningApplication) { self.process = process }

    private func currentOutlines() throws -> [(window: AXUIElement, outline: AXUIElement)] {
        let live = Set(try windows(process))
        if live != windowsSeen || outlines.isEmpty || outlines.contains(where: {
            axElement($0.outline, kAXWindowAttribute) != $0.window
        }) {
            outlines = try live.flatMap { window in
                try outlookControls(window).filter {
                    attribute($0, kAXRoleAttribute) as? String == kAXOutlineRole
                }.map { (window, $0) }
            }
            windowsSeen = live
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

    func folder(for account: String) throws -> (AXUIElement, AXUIElement) {
        let outlines = try currentOutlines()
        let rows = outlines.map { axList($0.outline, kAXRowsAttribute) }
        if rows != previousRows {
            previousRows = rows
            folders.removeAll()
        }
        if let cached = folders[account], try matches(cached.row, account: account) { return cached }
        var candidates: [(window: AXUIElement, row: AXUIElement)] = []
        for (outline, members) in zip(outlines, rows) {
            for row in members where try matches(row, account: account) {
                candidates.append((outline.window, row))
            }
        }
        guard let found = candidates.only else {
            throw Failure("Outlook could not identify a unique Drafts folder for the original account.")
        }
        folders[account] = found
        return found
    }

    func preservingSelection<T>(_ operation: () throws -> T) throws -> T {
        let selections = try currentOutlines().compactMap { window, outline in
            axList(outline, kAXSelectedRowsAttribute).only.map { (window, $0) }
        }
        defer {
            for (window, row) in selections where attribute(row, kAXSelectedAttribute) as? Bool == false {
                if (try? checkMailSurface(window)) != nil {
                    _ = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
        return try operation()
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private struct OutlookDraftRow {
    let window, table, row: AXUIElement

    func requireSelected() throws {
        guard axList(table, kAXSelectedRowsAttribute) == [row] else {
            throw Failure("The selected Outlook draft changed during verification.")
        }
    }
}

private func draftRow(account: String, subject: String, navigation: DraftNavigation, entry: OutlookEntry) throws -> OutlookDraftRow {
    let folderTitle = "Drafts • " + account
    let (window, folder) = try navigation.folder(for: account)
    // On cold launch Outlook may already display this very draft inline.
    let matchingInline = attribute(window, kAXTitleAttribute) as? String == folderTitle &&
        attribute(folder, kAXSelectedAttribute) as? Bool == true &&
        composeText(in: window).map { sameCompose(entry, $0) } == true
    if !matchingInline { try checkMailSurface(window) }
    if attribute(folder, kAXSelectedAttribute) as? Bool != true {
        guard AXUIElementSetAttributeValue(folder, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
        else { throw Failure("Outlook could not select Drafts.") }
    }
    return try waitForOutlook(6, "Outlook’s original account did not display the saved draft in its Drafts list.") {
        guard attribute(window, kAXTitleAttribute) as? String == folderTitle,
              attribute(folder, kAXSelectedAttribute) as? Bool == true else { return nil }
        let tables = try outlookControls(window).filter {
            attribute($0, kAXRoleAttribute) as? String == kAXTableRole && axLabel($0, equals: "Message List")
        }
        guard tables.count == 1 else { return nil }
        let table = tables[0]
        let matches = try axList(table, kAXRowsAttribute).filter { row in
            try outlookControls(row).contains { cell in
                attribute(cell, kAXRoleAttribute) as? String == kAXCellRole &&
                outlookDraftCellMatches(attribute(cell, kAXDescriptionAttribute) as? String ?? "", subject: subject)
            }
        }
        guard matches.count < 2 else { throw Failure("More than one draft matches in the original account.") }
        guard let row = matches.first else { return nil }
        return OutlookDraftRow(window: window, table: table, row: row)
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

@discardableResult
private func verifyMailboxBody(_ entry: OutlookEntry, navigation: DraftNavigation) throws -> OutlookDraftRow {
    let account = try accountForDraft(entry)
    guard let subject = entry["subject"] as? String, let body = entry["bodyText"] as? String else {
        throw Failure("The open draft's body is unavailable.")
    }
    let match = try draftRow(account: account, subject: subject, navigation: navigation, entry: entry)
    if composeText(in: match.window) != nil, axList(match.table, kAXSelectedRowsAttribute) != [match.row] {
        throw Failure("Another Outlook draft is open inline.")
    }
    try selectDraft(match)
    let expected = normalizedBody(body)
    let _: Bool = try waitForOutlook(9, "The displayed mailbox draft does not match the captured compose text.") {
        try match.requireSelected()
        if let inline = composeText(in: match.window), sameCompose(entry, inline) { return try draftSaved(match.window) ? true : nil }
        let controls = try outlookControls(match.window)
        guard controls.contains(where: { attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole &&
            attribute($0, kAXValueAttribute) as? String == subject }) else { return nil }
        let panes = controls.filter { attribute($0, kAXRoleAttribute) as? String == "AXWebArea" &&
            axLabel($0, equals: "Reading Pane") }
        guard panes.count == 1 else { return nil }
        // Keep document order when comparing the independent, read-only mailbox copy.
        var pending = [panes[0]], seen = Set<AXUIElement>(), text = ""
        while let element = pending.popLast() {
            guard seen.insert(element).inserted else { continue }
            guard seen.count <= 4096 else { throw Failure("Outlook's draft preview is incomplete.") }
            if attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole {
                text += " " + (attribute(element, kAXValueAttribute) as? String ?? "")
            } else { pending += axList(element).reversed() }
        }
        return normalizedBody(text) == expected ? true : nil
    }
    try match.requireSelected()
    return match
}

private let composeFields = ["subject", "bodyText", "from", "toTextField", "ccTextField", "bccTextField"]

func sameCompose(_ entry: [String: Any], _ fields: [String: String]) -> Bool {
    // Older checkpoints predate the native font and attachment observations.
    let capturedObservations = ["fontFingerprint", "attachmentNames"].filter { entry[$0] != nil }
    return (composeFields + capturedObservations).allSatisfy { entry[$0] as? String == fields[$0] }
}

private func checkpointEntries(_ data: Data) throws -> [OutlookEntry] {
    guard let state = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          state["version"] as? Int == 1, let entries = state["windows"] as? [OutlookEntry] else {
        throw Failure("The saved Outlook session could not be read.")
    }
    return entries
}

func beginOutlookCapture(at file: URL) throws -> () throws -> Void {
    let process = try requireOutlook()
    func windowKeys() throws -> [AXUIElement: OutlookWindowKey] {
        var keys: [AXUIElement: OutlookWindowKey] = [:]
        for window in try windows(process) {
            guard let key = OutlookWindowKey(window) else { throw Failure("An Outlook window could not be identified.") }
            keys[window] = key
        }
        return keys
    }
    let keys = try? windowKeys()
    let initial = try outlookScript("prepare", file: file)
    let scriptable = (initial["windows"] as? [OutlookEntry])?.contains {
        ["draft", "unprotected", "message"].contains($0["kind"] as? String ?? "")
    } ?? true
    return {
        guard !process.isTerminated else { throw Failure("Outlook closed during capture.") }
        // Legacy items can change identity or contents inside the same visible window.
        let reusable = !scriptable && keys != nil && keys == (try? windowKeys())
        let state = try reusable ? initial : outlookScript("prepare", file: file)
        try finishOutlookCapture(at: file, process: process, state: state)
    }
}

func prepareOutlookSession(at file: URL) throws {
    try beginOutlookCapture(at: file)()
}

private func finishOutlookCapture(at file: URL, process: NSRunningApplication, state: [String: Any]) throws {
    guard !process.isTerminated else { throw Failure("Outlook closed during capture.") }
    let initial = try popOutOutlookReplies(process, state: state)
    var entries = try inspectOutlook(process, file: file, save: true, initial: initial)
    let navigation = DraftNavigation(process)
    var seen = Set<[String]>()
    for index in entries.indices where entries[index]["kind"] as? String == "draftText" {
        let entry = entries[index], account = try accountForDraft(entry)
        guard let subject = entry["subject"] as? String, seen.insert([account, subject]).inserted else {
            throw Failure("Multiple open drafts have the same subject and account.")
        }
        let view = try composeEntryWindow(entry, process)
        try sendOutlookCommand(1, window: view, process: process) // Command-S in the verified compose window
        let _: Bool = try waitForOutlook {
            guard try draftSaved(view), let fields = composeText(in: view), sameCompose(entry, fields) else { return nil }
            return true
        }
        _ = try navigation.preservingSelection { try verifyMailboxBody(entry, navigation: navigation) }
        entries[index]["verifiedInDrafts"] = true
        entries[index]["accountLabel"] = account
    }
    let checkpoint: [String: Any] = ["version": 1, "windows": entries]
    try persist(JSONSerialization.data(withJSONObject: checkpoint, options: [.sortedKeys]), to: file)
}

private func comparableEntries(_ entries: [OutlookEntry]) throws -> [Data] {
    // Navigation to Drafts changes a main window's title. Geometry is a placement hint.
    try entries.map { entry in
        var content = entry
        for key in ["reason", "minimized", "bounds", "verifiedInDrafts", "accountLabel"] { content.removeValue(forKey: key) }
        if entry["kind"] as? String == "mainWindow" { content.removeValue(forKey: "title") }
        return try JSONSerialization.data(withJSONObject: content, options: [.sortedKeys])
    }.sorted { $0.lexicographicallyPrecedes($1) }
}

func validateOutlookBeforeQuit(at file: URL) throws {
    let process = try requireOutlook(), saved = try checkpointEntries(Data(contentsOf: file))
    let navigation = DraftNavigation(process)
    // Recheck mailbox membership and the latest compose content just before termination.
    for entry in saved where entry["kind"] as? String == "draftText" {
        guard entry["verifiedInDrafts"] as? Bool == true else {
            throw Failure("The open Outlook draft has not been verified in Drafts.")
        }
        _ = try navigation.preservingSelection { try verifyMailboxBody(entry, navigation: navigation) }
    }
    let live = try inspectOutlook(process, file: file, save: false)
    guard try comparableEntries(live) == comparableEntries(saved) else {
        throw Failure("The open Outlook windows or draft contents changed. Outlook kept them open.")
    }
    for entry in live where entry["kind"] as? String == "draftText" {
        guard try draftSaved(composeEntryWindow(entry, process)) else { throw Failure("Outlook is still saving a draft.") }
    }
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
                                automatic: Bool) throws -> LiveWindow {
    let from = try accountForDraft(entry)
    guard automatic || (entry["verifiedInDrafts"] as? Bool == true && entry["accountLabel"] as? String == from),
          let title = entry["title"] as? String else { throw Failure("The draft recovery identity is incomplete.") }
    func candidates() throws -> [AXUIElement] {
        try windows(process).filter { view in
            if automatic && entry["inline"] as? Bool == true {
                guard let fields = composeText(in: view) else { return false }
                return sameCompose(entry, fields)
            }
            return attribute(view, kAXTitleAttribute) as? String == title
        }
    }
    let existing = try candidates()
    guard let launch = process.launchDate, existing.count <= 1 else {
        throw Failure("Outlook could not identify one compose window in this launch.")
    }
    if let view = existing.only {
        guard try hasComposeSubject(view, subject: entry["subject"] as? String) else {
            throw Failure("The open Outlook window could not be identified as the original compose.")
        }
        try focusOutlookWindow(view, process: process)
    }
    if let view = existing.only, let fields = composeText(in: view),
       fields["subject"] == entry["subject"] as? String, fields["from"] == entry["from"] as? String {
        let identity = windowNumber(view, process: process, launch: launch)
        if let identity, progress.recognizes(index: index, hash: hash, window: identity) { return identity }
    }
    // A user can open an unrelated compose window before Resume. Its title and
    // contents alone do not establish a unique match in the account's Drafts.
    return try navigation.preservingSelection {
        try reopenMailboxDraft(entry, navigation: navigation, existing: existing.only, launch: launch)
    }
}

private func reopenMailboxDraft(_ entry: OutlookEntry, navigation: DraftNavigation, existing: AXUIElement?, launch: Date) throws -> LiveWindow {
    let process = navigation.process
    let match = try verifyMailboxBody(entry, navigation: navigation)
    if existing == nil {
        if let fields = composeText(in: match.window), sameCompose(entry, fields) {
            _ = try popOutDraft(in: match.window, process: process)
        } else {
            // Command-O acts on the selection after the main window gains focus.
            try sendOutlookCommand(31, window: match.window, process: process, checkSelection: match.requireSelected)
        }
    }
    let compose: AXUIElement = try waitForOutlook(6, "Outlook could not identify the reopened compose window.") {
        let candidates = try windows(process).filter { view in
            if entry["inline"] as? Bool == true { return composeText(in: view).map { sameCompose(entry, $0) } == true }
            return attribute(view, kAXTitleAttribute) as? String == entry["title"] as? String
        }
        guard let view = candidates.only, try hasComposeSubject(view, subject: entry["subject"] as? String) else { return nil }
        return view
    }
    try focusOutlookWindow(compose, process: process)
    let _: Bool = try waitForOutlook(6, "Outlook could not verify the reopened editable draft.") {
        guard let fields = composeText(in: compose), sameCompose(entry, fields) else { return nil }
        return true
    }
    if let bounds = entry["bounds"] as? [String: Double], let x = bounds["x"], let y = bounds["y"],
       let w = bounds["width"], let h = bounds["height"] {
        try? place(compose, Window(position: .init(x: x, y: y), size: .init(width: w, height: h),
                                   minimized: entry["minimized"] as? Bool))
    }
    return try waitForOutlook(3, "Outlook reopened the draft but could not identify its native window for retry.") {
        windowNumber(compose, process: process, launch: launch)
    }
}

func restoreOutlookSession(from file: URL, automatic: Bool = false) async throws {
    let finish = try await beginOutlookRestore(from: file, automatic: automatic)
    try finish()
}

func beginOutlookRestore(from file: URL, automatic: Bool = false) async throws -> () throws -> Void {
    let checkpoint = try Data(contentsOf: file)
    let entries = try checkpointEntries(checkpoint)
    if Office.outlook.running == nil {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Office.outlook.rawValue)
        else { throw Failure("Outlook is not installed.") }
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
    let process = try requireOutlook()
    if automatic { try await AutomationSetup().requireForCommand(.outlook, capturedPID: process.processIdentifier) }
    if !entries.isEmpty {
        let _: Bool = try waitForOutlook(15) {
            guard let views = try? windows(process), !views.isEmpty else { return nil }
            return true
        }
    }
    let result = try outlookScript(automatic ? "automatic-restore" : "planned-restore", file: file)
    return {
        try finishOutlookRestore(from: file, process: process, checkpoint: checkpoint, entries: entries,
                                 skippedViews: result["skipped"] as? Int != 0, automatic: automatic)
    }
}

private func finishOutlookRestore(from file: URL, process: NSRunningApplication, checkpoint: Data,
                                  entries: [OutlookEntry], skippedViews: Bool, automatic: Bool) throws {
    guard !process.isTerminated else { throw Failure("Outlook closed during recovery.") }
    var issues = skippedViews ? ["Outlook could not restore a saved view."] : []
    let progressURL = file.appendingPathExtension("progress.json")
    let hash = Data(SHA256.hash(data: checkpoint)).base64EncodedString()
    let prior = try? JSONDecoder().decode(OutlookRestoreProgress.self, from: Data(contentsOf: progressURL))
    var progress = OutlookRestoreProgress(checkpointHash: hash)
    if let prior, prior.checkpointHash == hash { progress = prior }
    let navigation = DraftNavigation(process)
    for (index, entry) in entries.enumerated() where entry["kind"] as? String == "draftText" {
        do {
            let identity = try restoreNativeDraft(entry, process, index: index, hash: hash, progress: progress,
                                                  navigation: navigation, automatic: automatic)
            if progress.windows[index] != identity {
                progress.windows[index] = identity
                try persist(JSONEncoder().encode(progress), to: progressURL)
            }
        } catch { issues.append(error.localizedDescription) }
    }
    do { try restoreOutlookFolders(entries, file: file, process: process) }
    catch { issues.append(error.localizedDescription) }
    if let first = issues.first { throw Failure(first + " The checkpoint retains the last verified Drafts item. Resume Office can retry.") }
}
