import AppKit

/// The capture contains the document URL and window layout. It does not contain a sheet,
/// scroll position or durable per-view ID. Match the saved arrangement as a set per file.
func namedViewAssignments(saved: [Window], live: [Window]) throws -> [(saved: Int, live: Int)] {
    guard !saved.isEmpty, let file = saved.first?.file?.standardizedFileURL,
          saved.allSatisfy({ $0.file?.standardizedFileURL == file }),
          live.allSatisfy({ $0.file?.standardizedFileURL == file }) else {
        throw Failure("Cannot match windows belonging to different documents.")
    }
    guard live.count >= saved.count else { throw Failure("A captured view is still missing for \(file.lastPathComponent).") }
    var unused = Array(live.indices)
    var missing: [Int] = []
    var result: [(Int, Int)] = []
    // A view with missing AX attributes must not consume the only exact match for a
    // more fully specified frame.
    func specificity(_ view: Window) -> Int {
        [view.position != nil, view.size != nil, view.minimized != nil].filter { $0 }.count
    }
    let ordered = saved.indices.sorted { specificity(saved[$0]) > specificity(saved[$1]) }
    for index in ordered {
        if let match = unused.firstIndex(where: { namedFrameMatches(saved[index], live[$0]) }) {
            result.append((index, unused.remove(at: match)))
        } else {
            missing.append(index)
        }
    }
    // Extra windows might belong to the user. Reuse matches without moving an unidentified extra.
    if !missing.isEmpty, missing.count != unused.count {
        throw Failure("Extra views prevent matching the saved layout for \(file.lastPathComponent).")
    }
    result.append(contentsOf: zip(missing, unused))
    return result
}

private func namedFrameMatches(_ saved: Window, _ live: Window) -> Bool {
    if exactFrameMatches(saved, live) { return true }
    guard let origin = saved.position, let size = saved.size,
          let main = NSScreen.screens.first else { return false }
    // AX uses global top-left coordinates. NSScreen uses bottom-left coordinates.
    func axFrame(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: main.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }
    let frame = CGRect(origin: origin, size: size)
    for screen in NSScreen.screens {
        if let clipped = constrainedWindowFrame(frame, display: axFrame(screen.frame), visible: axFrame(screen.visibleFrame)) {
            var expected = saved
            expected.position = clipped.origin
            expected.size = clipped.size
            if exactFrameMatches(expected, live) { return true }
        }
    }
    return false
}

// Some Office documents open over the Dock but macOS clamps a later AX resize to the
// usable display area. Accept precisely that frame when the original was on one display.
func constrainedWindowFrame(_ frame: CGRect, display: CGRect, visible: CGRect) -> CGRect? {
    guard !frame.isEmpty, !visible.isEmpty, display.contains(frame), !visible.contains(frame) else { return nil }
    let width = min(frame.width, visible.width), height = min(frame.height, visible.height)
    return CGRect(x: max(visible.minX, min(frame.minX, visible.maxX - width)),
                  y: max(visible.minY, min(frame.minY, visible.maxY - height)), width: width, height: height)
}

func exactFrameMatches(_ saved: Window, _ live: Window) -> Bool {
    // AX can round a coordinate or size when displays use different scale factors.
    if let point = saved.position {
        guard let actual = live.position, abs(point.x - actual.x) <= 1, abs(point.y - actual.y) <= 1 else { return false }
    }
    if let size = saved.size {
        guard let actual = live.size, abs(size.width - actual.width) <= 1, abs(size.height - actual.height) <= 1 else { return false }
    }
    return saved.minimized == nil || saved.minimized == live.minimized
}

private func addExcelView(file: URL, observed: Int) throws {
    // Excel.sdef exposes "new window on workbook". Compare the full path and the
    // workbook's own window count inside the script before requesting a single new view.
    let script = """
        use framework "Foundation"
        on run argv
            set requestedFile to item 1 of argv
            set observedCount to (item 2 of argv) as integer
            if not (application id "com.microsoft.Excel" is running) then error "Excel has exited"
            with timeout of 8 seconds
                tell application id "com.microsoft.Excel"
                    set matchedBook to missing value
                    repeat with i from 1 to count workbooks
                        set b to workbook i
                        if (path of b as text) is not "" then
                            set localName to full name of b as text
                            if localName does not start with "/" and localName does not contain "://" then
                                try
                                    set localName to POSIX path of (localName as alias)
                                end try
                            end if
                            if ((current application's NSString's stringWithString:localName)'s isEqualToString:requestedFile) as boolean then
                                if matchedBook is not missing value then error "More than one workbook matches this path"
                                set matchedBook to b
                            end if
                        end if
                    end repeat
                    if matchedBook is missing value then error "Excel could not identify the open workbook"
                    if (count windows of matchedBook) is not observedCount then error "Excel and Accessibility report different window counts"
                    new window on workbook matchedBook
                end tell
            end timeout
            return "ok"
        end run
        """
    let task = Process(), output = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    task.arguments = ["-e", script, file.path, String(observed)]
    task.standardOutput = output
    task.standardError = output
    try task.run()
    let reply = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        throw Failure(String(decoding: reply.prefix(1000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

func restoreNamedViews(app: Office, entry: PlannedHost, process captured: NSRunningApplication? = nil) async throws {
    guard app != .outlook else { return }  // Outlook's adapter verifies mailbox views.
    let groups = Dictionary(grouping: entry.windows.compactMap { view in
        view.file.map { ($0.standardizedFileURL, view) }
    }, by: { $0.0 })
    guard !groups.isEmpty else { return }
    guard let process = captured ?? app.running, !process.isTerminated else { throw Failure("The editor closed before restoring its window layout.") }

    let live = Dictionary(grouping: try windows(process).compactMap { element -> Window? in
        guard let file = documentURL(element) else { return nil }
        return record(element, file: file)
    }, by: { $0.file?.standardizedFileURL })
    var problems: [String] = []
    for (file, group) in groups {
        if group.count == 1, let views = live[file], views.count == 1,
           namedFrameMatches(group[0].1, views[0]) { continue }
        do { try await restoreViews(of: file, saved: group.map { $0.1 }, app: app, process: process) }
        catch is CancellationError { throw CancellationError() }
        catch { problems.append(error.localizedDescription) }
    }
    if !problems.isEmpty { throw Failure(problems.joined(separator: "\n")) }
}

private func addViewFromWindowMenu(file: URL, target: AXUIElement, process: NSRunningApplication,
                                   observed: Int) async throws {
    let host = AXUIElementCreateApplication(process.processIdentifier)
    func focusedFile() -> URL? {
        guard let focused = attribute(host, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return documentURL(focused as! AXUIElement)
    }
    func children(_ parent: AXUIElement) -> [AXUIElement] {
        attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    guard !process.isTerminated, documentURL(target) == file else { throw Failure("The source view changed.") }
    if attribute(target, kAXMinimizedAttribute) as? Bool == true {
        guard AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else {
            throw Failure("Could not unminimize the source window.")
        }
    }
    _ = process.activate(options: [])
    guard AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success else {
        throw Failure("Could not raise the source window.")
    }
    for _ in 0..<15 where focusedFile() != file {
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    guard let bar = attribute(host, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
          let windowMenu = children(bar as! AXUIElement).first(where: { attribute($0, kAXTitleAttribute) as? String == "Window" }),
          let menu = children(windowMenu).first,
          let newWindow = children(menu).first(where: { attribute($0, kAXTitleAttribute) as? String == "New Window" }),
          attribute(newWindow, kAXEnabledAttribute) as? Bool == true else {
        throw Failure("The editor's New Window command is unavailable.")
    }
    guard try windows(process).filter({ documentURL($0) == file }).count == observed,
          process.isActive, focusedFile() == file else { throw Failure("The active document changed before adding a view.") }
    guard AXUIElementPerformAction(newWindow, kAXPressAction as CFString) == .success else {
        throw Failure("The editor declined to create a view.")
    }
}

private func restoreViews(of file: URL, saved: [Window], app: Office, process: NSRunningApplication) async throws {
    func views() throws -> [AXUIElement] {
        guard !process.isTerminated else { throw Failure("The editor restarted while restoring windows.") }
        return try windows(process).filter { documentURL($0) == file }
    }

    var live = try views()
    // The document adapter may have just opened this file. AX can initially lag its model.
    for _ in 0..<15 where live.isEmpty {
        try await Task.sleep(nanoseconds: 100_000_000)
        live = try views()
    }
    guard !live.isEmpty else { throw Failure("No window exposes the captured file \(file.lastPathComponent).") }
    while live.count < saved.count {
        let previous = live.count
        if app == .excel {
            try addExcelView(file: file, observed: previous)
        } else {
            try await addViewFromWindowMenu(file: file, target: live[0], process: process, observed: previous)
        }
        for _ in 0..<25 where live.count == previous {
            try await Task.sleep(nanoseconds: 100_000_000)
            live = try views()
        }
        guard live.count == previous + 1 else { throw Failure("The editor did not confirm exactly one new view of \(file.lastPathComponent).") }
    }
    let assignments = try namedViewAssignments(saved: saved, live: live.map(record))
    for pair in assignments {
        let target = live[pair.live]
        guard documentURL(target) == file else { throw Failure("The window changed document during restore.") }
        let frame = saved[pair.saved]
        if !exactFrameMatches(frame, record(target)) { try place(target, frame) }
    }
    for attempt in 0..<15 {
        let current = try views().map(record)
        if let confirmed = try? namedViewAssignments(saved: saved, live: current),
           confirmed.allSatisfy({ namedFrameMatches(saved[$0.saved], current[$0.live]) }) { break }
        guard attempt < 14 else { throw Failure("Could not verify the restored views of \(file.lastPathComponent).") }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
}
