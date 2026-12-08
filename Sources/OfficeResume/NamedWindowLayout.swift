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

private func screenBounds(from screens: [(display: CGRect, visible: CGRect)]? = nil) -> [(display: CGRect, visible: CGRect)] {
    if let screens { return screens }
    let read: () -> [(display: CGRect, visible: CGRect)] = {
        guard let main = NSScreen.screens.first else { return [] }
        // AX uses global top-left coordinates. NSScreen uses bottom-left coordinates.
        func axFrame(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: main.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        return NSScreen.screens.map { (axFrame($0.frame), axFrame($0.visibleFrame)) }
    }
    return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
}

func namedFrameMatches(_ saved: Window, _ live: Window,
                               screens: [(display: CGRect, visible: CGRect)]? = nil) -> Bool {
    guard let origin = saved.position, let size = saved.size else { return exactFrameMatches(saved, live) }
    let frame = CGRect(origin: origin, size: size)
    let available = screenBounds(from: screens)
    if let projected = projectedWindowFrame(frame, screens: available) {
        var expected = saved
        expected.position = projected.origin
        expected.size = projected.size
        return exactFrameMatches(expected, live)
    }
    return exactFrameMatches(saved, live)
}

// Some Office documents open over the Dock but macOS clamps a later AX resize to the
// usable display area. Accept precisely that frame when the original was on one display.
func constrainedWindowFrame(_ frame: CGRect, display: CGRect, visible: CGRect) -> CGRect? {
    guard !frame.isEmpty, !visible.isEmpty, display.contains(frame), !visible.contains(frame) else { return nil }
    let width = min(frame.width, visible.width), height = min(frame.height, visible.height)
    return CGRect(x: max(visible.minX, min(frame.minX, visible.maxX - width)),
                  y: max(visible.minY, min(frame.minY, visible.maxY - height)), width: width, height: height)
}

/// Project a saved window frame onto the best currently connected display's visible area
/// so unplugged monitors, spanning windows, or overhanging frames restore cleanly without failing.
func projectedWindowFrame(_ frame: CGRect, screens: [(display: CGRect, visible: CGRect)]) -> CGRect? {
    guard !frame.isEmpty, !screens.isEmpty else { return nil }
    for screen in screens where screen.display.contains(frame) {
        if screen.visible.contains(frame) { return frame }
        return constrainedWindowFrame(frame, display: screen.display, visible: screen.visible)
    }
    let valid = screens.filter { !$0.visible.isEmpty }
    guard !valid.isEmpty else { return nil }
    let target = valid.max { lhs, rhs in
        let lArea = lhs.display.intersection(frame)
        let rArea = rhs.display.intersection(frame)
        let lScore = lArea.isNull ? 0 : lArea.width * lArea.height
        let rScore = rArea.isNull ? 0 : rArea.width * rArea.height
        if lScore != rScore { return lScore < rScore }
        let lDist = hypot(lhs.visible.midX - frame.midX, lhs.visible.midY - frame.midY)
        let rDist = hypot(rhs.visible.midX - frame.midX, rhs.visible.midY - frame.midY)
        return lDist > rDist
    } ?? valid[0]
    let visible = target.visible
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
    // Excel.sdef exposes "new window on workbook". Compare canonically normalized,
    // symlink-resolved paths and the workbook's own window count before adding a view.
    let canonical = file.isFileURL ? file.resolvingSymlinksInPath().path : file.absoluteString
    let script = """
        use framework "Foundation"
        on canonicalPath(p)
            set s to current application's NSString's stringWithString:p
            if p starts with "/" then set s to s's stringByResolvingSymlinksInPath()
            return s's precomposedStringWithCanonicalMapping()
        end canonicalPath
        on run argv
            set requestedFile to my canonicalPath(item 1 of argv)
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
                            if ((my canonicalPath(localName))'s isEqualToString:requestedFile) as boolean then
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
    _ = try runSubprocess("/usr/bin/osascript", ["-e", script, canonical, String(observed)], timeout: .seconds(10))
}

private enum AdditionalViewCommand {
    case workbookCommand
    case windowMenu
}

func beginNamedWindowLayout<T>(app: Office, savedWindows: [Window], process: NSRunningApplication,
                               completed: @escaping () throws -> T) async throws -> HostOperation<T> {
    guard app != .outlook else { return .finished(try completed()) } // Outlook verifies mailbox views.
    var groups: [URL: [Window]] = [:]
    for view in savedWindows {
        guard let file = view.file else { continue }
        groups[file.isFileURL ? file.standardizedFileURL : file, default: []].append(view)
    }
    guard !groups.isEmpty else { return .finished(try completed()) }
    let command: AdditionalViewCommand = app == .excel ? .workbookCommand : .windowMenu
    func finish() async throws -> T {
        try await restoreNamedViews(app: app, groups: groups, process: process, command: command)
        return try completed()
    }
    if command == .windowMenu, groups.values.contains(where: { $0.count > 1 }) { return .foreground(finish) }
    return .finished(try await finish())
}

private func restoreNamedViews(app: Office, groups: [URL: [Window]], process: NSRunningApplication,
                               command: AdditionalViewCommand) async throws {
    guard !process.isTerminated else { throw Failure("The editor closed before restoring its window layout.") }
    let screens = await MainActor.run { screenBounds() }
    // Layout is optional once the documents have been recovered.
    try Task.checkCancellation()
    guard let visibleWindows = try? windows(process) else { return }
    let live = Dictionary(grouping: visibleWindows.compactMap { element -> Window? in
        guard let file = editorWindowURL(element) else { return nil }
        return record(element, file: file)
    }, by: { $0.file.map { $0.isFileURL ? $0.standardizedFileURL : $0 } })
    for (file, saved) in groups {
        if saved.count == 1, let views = live[file], views.count == 1,
           namedFrameMatches(saved[0], views[0], screens: screens) { continue }
        do { try await restoreViews(of: file, saved: saved, process: process, command: command, screens: screens) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Window layout placement is best-effort: keep restoring remaining views without failing.
            print("\(app): skipped layout for \(file.lastPathComponent) (\(error.localizedDescription))")
        }
    }
}

private func localizedMenuTitles(for key: String, fallback: String, in process: NSRunningApplication) -> Set<String> {
    var titles: Set<String> = [fallback]
    if let bundleURL = process.bundleURL, let bundle = Bundle(url: bundleURL) {
        let localized = bundle.localizedString(forKey: key, value: fallback, table: nil)
        if !localized.isEmpty { titles.insert(localized) }
    }
    return titles
}

private func addViewFromWindowMenu(file: URL, target: AXUIElement, process: NSRunningApplication,
                                   observed: Int) async throws {
    let host = AXUIElementCreateApplication(process.processIdentifier)
    func focusedFile() -> URL? {
        guard let focused = attribute(host, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return editorWindowURL(focused as! AXUIElement)
    }
    func children(_ parent: AXUIElement) -> [AXUIElement] {
        attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    guard !process.isTerminated, editorWindowURL(target) == file else { throw Failure("The source view changed.") }
    if attribute(target, kAXMinimizedAttribute) as? Bool == true {
        guard AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else {
            throw Failure("Could not unminimize the source window.")
        }
    }
    _ = process.activate(options: [])
    guard AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success else {
        throw Failure("Could not raise the source window.")
    }
    if focusedFile() != file {
        let arrival = await EditorWindowArrival(process: process)
        _ = try await arrival.observe(focusedFile, until: { $0 == file })
    }
    let windowTitles = localizedMenuTitles(for: "Window", fallback: "Window", in: process)
    let newWindowTitles = localizedMenuTitles(for: "New Window", fallback: "New Window", in: process)
    guard let bar = attribute(host, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
          let windowMenu = children(bar as! AXUIElement).first(where: {
              (attribute($0, kAXTitleAttribute) as? String).map { windowTitles.contains($0) } == true
          }),
          let menu = children(windowMenu).first,
          let newWindow = children(menu).first(where: {
              (attribute($0, kAXTitleAttribute) as? String).map { newWindowTitles.contains($0) } == true
          }),
          attribute(newWindow, kAXEnabledAttribute) as? Bool == true else {
        throw Failure("The editor's New Window command is unavailable.")
    }
    guard try windows(process).filter({ editorWindowURL($0) == file }).count == observed,
          process.isActive, focusedFile() == file else { throw Failure("The active document changed before adding a view.") }
    guard AXUIElementPerformAction(newWindow, kAXPressAction as CFString) == .success else {
        throw Failure("The editor declined to create a view.")
    }
}

private func restoreViews(of file: URL, saved: [Window], process: NSRunningApplication, command: AdditionalViewCommand,
                          screens: [(display: CGRect, visible: CGRect)]) async throws {
    func views() throws -> [AXUIElement] {
        guard !process.isTerminated else { throw Failure("The editor restarted while restoring windows.") }
        return try windows(process).filter { editorWindowURL($0) == file }
    }

    var live = try views()
    var arrival: EditorWindowArrival?
    if live.isEmpty {
        arrival = await EditorWindowArrival(process: process)
        if let arrival { live = try await arrival.observe(views, until: { !$0.isEmpty }) }
    }
    guard !live.isEmpty else { throw Failure("No window exposes the captured file \(file.lastPathComponent).") }
    while live.count < saved.count {
        let previous = live.count
        switch command {
        case .workbookCommand:
            try addExcelView(file: file, observed: previous)
        case .windowMenu:
            try await addViewFromWindowMenu(file: file, target: live[0], process: process, observed: previous)
        }
        live = try views()
        if live.count == previous {
            if arrival == nil { arrival = await EditorWindowArrival(process: process) }
            if let arrival { live = try await arrival.observe(views, until: { $0.count != previous }) }
        }
        guard live.count == previous + 1 else { break }
    }
    let liveRecords = live.map { record($0, file: file) }
    guard let assignments = try? namedViewAssignments(saved: saved, live: liveRecords) else { return }
    for pair in assignments {
        let target = live[pair.live]
        guard editorWindowURL(target) == file else { continue }
        var frame = saved[pair.saved]
        if let origin = frame.position, let size = frame.size,
           let projected = projectedWindowFrame(CGRect(origin: origin, size: size), screens: screens) {
            frame.position = projected.origin
            frame.size = projected.size
        }
        if !exactFrameMatches(frame, record(target, file: file)) { try? place(target, frame) }
    }
}
