import AppKit

/// The capture contains the document URL and window layout. It does not contain a sheet,
/// scroll position or durable per-view ID. Match the saved arrangement as a set per file.
func namedViewAssignments(saved: [Window], live: [Window],
                          screens: [(display: CGRect, visible: CGRect)]? = nil) throws -> [(saved: Int, live: Int)] {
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
        if let match = unused.firstIndex(where: { namedFrameMatches(saved[index], live[$0], screens: screens) }) {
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

struct EditorDisplayTopology: Codable, Equatable {
    private let frames: [CGRect]

    init?(displays: [CGRect]) {
        guard let primary = displays.first, !primary.isEmpty else { return nil }
        // The primary display determines AX coordinates. Secondary enumeration order can vary.
        frames = [primary] + displays.dropFirst().sorted {
            [$0.minX, $0.minY, $0.width, $0.height].lexicographicallyPrecedes([$1.minX, $1.minY, $1.width, $1.height])
        }
    }

    @MainActor static func current() -> Self? { Self(displays: screenBounds().map(\.display)) }
}

struct EditorDisplayLayouts: Codable, Equatable {
    private struct Profile: Codable, Equatable {
        let topology: EditorDisplayTopology
        let windows: [Window]
    }

    private var profiles: [Profile] = []
    private var active: EditorDisplayTopology?
    private var preserving = false

    mutating func capture(_ windows: [Window], on topology: EditorDisplayTopology) {
        let profile = profiles.first { $0.topology == topology }
        if active != topology {
            active = topology
            preserving = profile != nil
        }
        // macOS may reposition live windows on reconnection. Keep the remembered
        // arrangement until a capture shows that arrangement again.
        if preserving, let profile {
            let current = Dictionary(grouping: windows, by: \.file)
            let shared = Dictionary(grouping: profile.windows, by: \.file).filter { current[$0.key] != nil }
            guard !shared.isEmpty, shared.allSatisfy({ file, saved in
                var candidates = current[file] ?? []
                guard saved.count == candidates.count else { return false }
                for var frame in saved {
                    frame.minimized = nil
                    guard let index = candidates.firstIndex(where: { exactFrameMatches(frame, $0) }) else { return false }
                    candidates.remove(at: index)
                }
                return true
            }) else { return }
            preserving = false
        }
        profiles.removeAll { $0.topology == topology }
        profiles.insert(Profile(topology: topology, windows: windows), at: 0)
        if profiles.count > 4 { profiles.removeLast(profiles.count - 4) }
    }

    func preferredWindows(_ latest: [Window], on topology: EditorDisplayTopology?) -> [Window] {
        guard let topology, let profile = profiles.first(where: { $0.topology == topology }) else { return latest }
        let preferred = Dictionary(grouping: profile.windows, by: \.file)
        let counts = Dictionary(grouping: latest, by: \.file).mapValues(\.count)
        var next: [URL: Int] = [:]
        return latest.map { window in
            guard let file = window.file, let options = preferred[file], options.count == counts[file] else { return window }
            let index = next[file, default: 0]
            next[file] = index + 1
            var remembered = options[index]
            remembered.position = remembered.position ?? window.position
            remembered.size = remembered.size ?? window.size
            remembered.minimized = window.minimized
            return remembered
        }
    }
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
    case windowMenu(requiresActivation: Bool)
}

struct ObservedNamedView<Handle> {
    let handle: Handle
    let frame: Window
}

func namedLayoutURL(_ file: URL) -> URL {
    file.isFileURL ? file.standardizedFileURL : file
}

func wordLayoutFilesNeedingFocus(_ groups: [URL: [Window]], observed: [Window]) -> Set<URL> {
    var counts: [URL: Int] = [:]
    for view in observed {
        if let file = view.file { counts[namedLayoutURL(file), default: 0] += 1 }
    }
    return Set(groups.compactMap { file, saved in
        saved.count > 1 && counts[file, default: 0] < saved.count ? file : nil
    })
}

func beginNamedWindowLayout<T>(app: Office, savedWindows: [Window], process: NSRunningApplication,
                               inventory: [ObservedNamedView<AXUIElement>]? = nil,
                               identity: NamedEditorLayoutIdentity? = nil,
                               metrics: RecoveryMetrics? = nil,
                               completed: @escaping () throws -> T) async throws -> HostOperation<T> {
    guard app != .outlook else { return .finished(try completed()) } // Outlook verifies mailbox views.
    var groups: [URL: [Window]] = [:]
    for view in savedWindows {
        guard let file = view.file else { continue }
        groups[namedLayoutURL(file), default: []].append(view)
    }
    guard !groups.isEmpty else { return .finished(try completed()) }
    guard !process.isTerminated else { throw Failure("The editor closed before restoring its window layout.") }
    try Task.checkCancellation()
    guard let initial = inventory ?? (try? windows(process).map {
        ObservedNamedView(handle: $0, frame: recordEditorWindow($0))
    }) else {
        metrics?.addWindows(WindowRestoreCounts(unplaced: groups.values.reduce(0) { $0 + $1.count }))
        return .finished(try completed())
    }
    let screens = await MainActor.run { screenBounds() }
    let command: AdditionalViewCommand = app == .excel ? .workbookCommand : .windowMenu(requiresActivation: app == .word)
    let focusFiles = app == .word ? wordLayoutFilesNeedingFocus(groups, observed: initial.map(\.frame)) : []
    let background = groups.filter { !focusFiles.contains($0.key) }
    if !background.isEmpty {
        try await restoreNamedViews(app: app, groups: background, process: process, command: command,
                                    initial: initial, screens: screens, identity: identity, metrics: metrics)
    }
    if focusFiles.isEmpty { return .finished(try completed()) }
    let foreground = groups.filter { focusFiles.contains($0.key) }
    return .foreground {
        try await restoreNamedViews(app: app, groups: foreground, process: process, command: command,
                                    initial: initial, screens: screens, identity: identity, metrics: metrics)
        return try completed()
    }
}

private func restoreNamedViews(app: Office, groups: [URL: [Window]], process: NSRunningApplication,
                               command: AdditionalViewCommand, initial: [ObservedNamedView<AXUIElement>],
                               screens: [(display: CGRect, visible: CGRect)], identity: NamedEditorLayoutIdentity?,
                               metrics: RecoveryMetrics?) async throws {
    let started = ContinuousClock.now
    defer { metrics?.add(\.layout, since: started) }
    guard !process.isTerminated else { throw Failure("The editor closed before restoring its window layout.") }
    var arrival: EditorWindowArrival?
    var currentIdentity = identity
    func readFrame(_ view: AXUIElement) -> Window {
        guard let currentIdentity else { return recordEditorWindow(view) }
        let (frame, caption) = readEditorView(view)
        return currentIdentity.boundFrame(frame, caption: caption)
    }
    func fileOf(_ view: AXUIElement, for expected: URL) -> URL? {
        if currentIdentity?.files.contains(expected) == true { return readFrame(view).file.map(namedLayoutURL) }
        return editorWindowURL(view).map(namedLayoutURL)
    }
    let counts = try await restoreNamedWindowGroups(groups, initial: initial, screens: screens, refresh: { file in
        guard !process.isTerminated else { throw Failure("The editor restarted while restoring windows.") }
        return try windows(process).filter { fileOf($0, for: file) == file }
    }, measure: readFrame, observe: { read, ready in
        if arrival == nil { arrival = await EditorWindowArrival(process: process) }
        guard let arrival else { return [] }
        return try await arrival.observe(read, until: ready)
    }, add: { file, target, previous in
        switch command {
        case .workbookCommand:
            guard !process.isTerminated else { throw Failure("The editor restarted while restoring windows.") }
            try addExcelView(file: file, observed: previous)
        case .windowMenu(let requiresActivation):
            try await addViewFromWindowMenu(file: file, target: target, process: process, observed: previous,
                                           requiresActivation: requiresActivation, fileOf: { fileOf($0, for: file) },
                                           verifyBeforeCommand: {
                if currentIdentity?.files.contains(file) == true, editorWindowURL(target) == nil,
                   let read = currentIdentity?.readDocuments {
                    currentIdentity?.documents = try read()
                }
            })
        }
    }, move: { target, file, frame in
        guard !process.isTerminated else { throw Failure("The editor closed during window placement.") }
        let current = readFrame(target)
        guard current.file.map(namedLayoutURL) == file else { throw Failure("The window changed before placement.") }
        if !exactFrameMatches(frame, current) { try place(target, frame) }
    }, onSkip: { file, error in
        print("\(app): skipped layout for \(file.lastPathComponent) (\(error.localizedDescription))")
    })
    metrics?.addWindows(counts)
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
                                   observed: Int, requiresActivation: Bool, fileOf: (AXUIElement) -> URL?,
                                   verifyBeforeCommand: () throws -> Void) async throws {
    let host = AXUIElementCreateApplication(process.processIdentifier)
    func focusedFile() -> URL? {
        guard let focused = attribute(host, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return fileOf(focused as! AXUIElement)
    }
    func children(_ parent: AXUIElement) -> [AXUIElement] {
        attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    guard !process.isTerminated, fileOf(target) == file else { throw Failure("The source view changed.") }
    if attribute(target, kAXMinimizedAttribute) as? Bool == true {
        guard AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else {
            throw Failure("Could not unminimize the source window.")
        }
    }
    // Word can target the previously active document if called from the background,
    // even when AX reports that the requested window is focused. PowerPoint uses
    // the raised window in its own process and does not need app activation.
    if requiresActivation { _ = process.activate(options: []) }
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
    try verifyBeforeCommand()
    guard try windows(process).filter({ fileOf($0) == file }).count == observed,
          !requiresActivation || process.isActive, focusedFile() == file else { throw Failure("The active document changed before adding a view.") }
    guard AXUIElementPerformAction(newWindow, kAXPressAction as CFString) == .success else {
        throw Failure("The editor declined to create a view.")
    }
}

@discardableResult
func restoreNamedWindowGroups<Handle: Equatable>(_ groups: [URL: [Window]], initial: [ObservedNamedView<Handle>],
                                    screens: [(display: CGRect, visible: CGRect)],
                                    refresh: @escaping (URL) throws -> [Handle], measure: (Handle) -> Window,
                                    observe: (() throws -> [Handle], ([Handle]) -> Bool) async throws -> [Handle],
                                    add: (URL, Handle, Int) async throws -> Void,
                                    move: (Handle, URL, Window) throws -> Void,
                                    onSkip: (URL, Error) -> Void) async throws -> WindowRestoreCounts {
    var liveByFile: [URL: [ObservedNamedView<Handle>]] = [:]
    for view in initial {
        if let file = view.frame.file { liveByFile[namedLayoutURL(file), default: []].append(view) }
    }
    var counts = WindowRestoreCounts()
    for (file, saved) in groups {
        try Task.checkCancellation()
        let previousViews = liveByFile[file] ?? []
        var handles = previousViews.map(\.handle)
        var known = previousViews
        do {
            func read() throws -> [Handle] { try refresh(file) }
            if handles.isEmpty {
                handles = try read()
                if handles.isEmpty { handles = try await observe(read, { !$0.isEmpty }) }
            }
            guard !handles.isEmpty else { throw Failure("No window exposes the captured file \(file.lastPathComponent).") }
            let inventoryChanged = previousViews.isEmpty || handles.count < saved.count
            while handles.count < saved.count {
                let previous = handles.count
                try await add(file, handles[0], previous)
                handles = try read()
                if handles.count == previous {
                    handles = try await observe(read, { $0.count != previous })
                }
                guard handles.count == previous + 1 else { break }
                counts.recreated += 1
            }
            let frames = inventoryChanged ? handles.map(measure) : previousViews.map(\.frame)
            known = zip(handles, frames).map { ObservedNamedView(handle: $0, frame: $1) }
            let assignments = try namedViewAssignments(saved: saved, live: frames, screens: screens)
            for pair in assignments {
                var frame = saved[pair.saved]
                if let origin = frame.position, let size = frame.size,
                   let projected = projectedWindowFrame(CGRect(origin: origin, size: size), screens: screens) {
                    frame.position = projected.origin
                    frame.size = projected.size
                }
                do {
                    if !exactFrameMatches(frame, frames[pair.live]) { try move(handles[pair.live], file, frame) }
                    counts.placed += 1
                } catch is CancellationError { throw CancellationError() }
                catch {
                    counts.unplaced += 1
                    onSkip(file, error)
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            // Window layout placement is best-effort: keep restoring remaining views without failing.
            var confirmed = known.filter { handles.contains($0.handle) }.map(\.frame)
            var matching = 0
            for frame in saved {
                if let index = confirmed.firstIndex(where: { namedFrameMatches(frame, $0, screens: screens) }) {
                    matching += 1
                    confirmed.remove(at: index)
                }
            }
            counts.placed += matching
            counts.missing += max(0, saved.count - handles.count)
            counts.unplaced += min(saved.count, handles.count) - matching
            onSkip(file, error)
        }
    }
    return counts
}
