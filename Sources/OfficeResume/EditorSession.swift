import AppKit
import Carbon
import Foundation

private struct EditorInstance: Codable, Equatable {
    let pid: pid_t
    let launch: Date

    init(pid: pid_t, launch: Date) {
        self.pid = pid
        self.launch = launch
    }

    init(_ app: Office) throws {
        guard let process = app.running, !process.isTerminated, let launch = process.launchDate else {
            throw Failure("Cannot identify the running editor")
        }
        self.init(pid: process.processIdentifier, launch: launch)
    }
}

struct EditorDocument: Hashable {
    var key: String { path.isEmpty ? "untitled:" + name : "file:" + path }
    let name: String
    let path: String
    let saved: Bool
}

private struct EditorItem: Codable {
    var id = UUID()
    let name: String
    var path: String
    var frame: Window?
    var untitledViewCount: Int?
    var untitledFrames: [Window]?
    var originalWindow: LiveWindow?
    var protected = false
    var closed = false
    var restoreStarted: EditorInstance?
    var restored: EditorInstance?
    var beforeRestore: [String]?
    var newName: String?
    var newWindow: LiveWindow?
    var clearingMarker: EditorInstance?

    func captureURL(_ directory: URL, _ format: String) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension(format)
    }
}

private struct EditorInventory: Codable {
    let version: Int
    let app: Office
    let instance: EditorInstance
    var items: [EditorItem]
    var nativeQuit: Bool? = nil

    static func load(_ directory: URL, _ app: Office) throws -> Self {
        let state = try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent("editor.json")))
        guard state.version == 1, state.app == app, Set(state.items.map(\.id)).count == state.items.count else {
            throw Failure("Invalid editor inventory")
        }
        return state
    }

    func write(_ directory: URL, durable: Bool = false) throws {
        let data = try JSONEncoder().encode(self)
        let target = directory.appendingPathComponent("editor.json")
        if durable {
            try persist(data, to: target)
        } else {
            try data.write(to: target, options: .atomic)
        }
    }
}

// Seed a replacement before publishing its staging pointer. The old generation stays
// intact until the existing checkpoint retirement rules can prove it is redundant.
func carryEditorCheckpoint(_ app: Office, from previous: PlannedHost?, staged: PlannedHost?,
                           into replacement: PlannedHost, root: URL) throws {
    let host = try EditorAdapter(app)
    let destination = replacement.directory(app, in: root)
    let instance = EditorInstance(pid: replacement.pid, launch: replacement.launch)
    var inventory = EditorInventory(version: 1, app: app, instance: instance, items: [])
    var ids: Set<UUID> = []
    var named: Set<URL> = []
    let predecessors = [staged, previous].compactMap { $0 }
    for predecessor in predecessors {
        let source = predecessor.directory(app, in: root)
        _ = try profileDestination(source.appendingPathComponent("editor.json").path)
        let prior = try EditorInventory.load(source, app)
        for var item in prior.items where ids.insert(item.id).inserted {
            if let file = editorDocumentURL(item.path) {
                guard named.insert(namedLayoutURL(file)).inserted else { continue }
            } else if item.path.isEmpty {
                // A successfully recovered untitled window belongs to the live inventory now.
                guard item.restored != instance else { continue }
                for suffix in [".", "-fragment."] {
                    let name = item.id.uuidString + suffix + host.ext
                    let capture = try profileDestination(source.appendingPathComponent(name).path)
                    guard FileManager.default.fileExists(atPath: capture.path) else { continue }
                    guard try capture.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw Failure("An earlier recovery copy is unreadable.")
                    }
                    let copy = destination.appendingPathComponent(name)
                    try FileManager.default.copyItem(at: capture, to: copy)
                    let writer = try FileHandle(forReadingFrom: copy)
                    defer { try? writer.close() }
                    try writer.synchronize()
                }
            }
            item.closed = true
            inventory.items.append(item)
        }
    }
    try inventory.write(destination, durable: true)
}

@discardableResult
func retireSupersededEditorInventory(_ app: Office, previous: PlannedHost, replacement: PlannedHost, root: URL) -> Bool {
    guard app != .outlook, previous.generation != replacement.generation,
          previous.resumedLaunch != nil, previous.skippedItems ?? 0 == 0, previous.quitIncomplete != true,
          let before = previous.capturedAt, let after = replacement.capturedAt, after > before else { return false }
    // An interrupted command can still own the old generation even after the
    // current-session pointer was replaced.
    do {
        guard let published = try PlannedSession.read(root),
              published.hosts[app.rawValue]?.generation == replacement.generation else { return false }
        if try interruptedHost(app, in: root)?.generation == previous.generation { return false }
    } catch { return false }
    let older = previous.directory(app, in: root)
    let newer = replacement.directory(app, in: root)
    let metadata = older.appendingPathComponent("editor.json")
    guard (try? profileDestination(metadata.path)) != nil,
          (try? profileDestination(newer.appendingPathComponent("editor.json").path)) != nil,
          (try? FileManager.default.contentsOfDirectory(atPath: older.path)) == ["editor.json"],
          (try? metadata.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
          let oldInventory = try? EditorInventory.load(older, app),
          let newInventory = try? EditorInventory.load(newer, app),
          !oldInventory.items.isEmpty, oldInventory.items.allSatisfy({ !$0.path.isEmpty && editorDocumentURL($0.path) != nil }),
          Set(oldInventory.items.compactMap { editorDocumentURL($0.path) }).isSubset(of:
            Set(newInventory.items.compactMap { editorDocumentURL($0.path) })),
          previous.windows.allSatisfy({ $0.file != nil }) else { return false }
    let coverage = namedWindowCoverage(replacement.windows)
    guard namedWindowCoverage(previous.windows).allSatisfy({ coverage[$0.key, default: 0] >= $0.value }),
          unlink(metadata.path) == 0 else { return false }
    // Never recursively remove an inventory or a generation that can contain
    // another host's checkpoint or recovery artifacts.
    _ = rmdir(older.path)
    _ = rmdir(older.deletingLastPathComponent().path)
    return true
}

func editorTool(_ path: String, _ args: [String], input: String? = nil, work: URL? = nil,
                timeout: DispatchTimeInterval = .seconds(20)) throws -> Data {
    try runSubprocess(path, args, input: input, work: work, timeout: timeout)
}

func confirmedEditorWindow<T>(_ identity: LiveWindow?, find: (LiveWindow) throws -> T?) throws -> T {
    guard let identity, let view = try find(identity) else { throw Failure("Cannot verify the recovered document window") }
    return view
}

func needsAdditionalUntitledView(_ app: Office, captured: Int, live: Int) throws -> Bool {
    guard captured > 0, live > 0, live <= captured else { throw Failure("The untitled views are ambiguous") }
    if captured == live { return false }
    guard app == .excel else { throw Failure("The original views are still pending") }
    return true
}

func untitledCaptionIndices(_ captions: [String], titles: [String?]) throws -> [Int] {
    guard !captions.isEmpty, Set(captions).count == captions.count else { throw Failure("Ambiguous native window captions") }
    return try captions.map { caption in
        let matches = titles.indices.filter { titles[$0] == caption }
        guard !caption.isEmpty, matches.count == 1 else { throw Failure("Cannot identify this native window") }
        return matches[0]
    }
}

func createdEditorDocument(_ name: String, excluding before: Set<String>, in documents: [EditorDocument]) throws -> EditorDocument? {
    guard !name.isEmpty, !before.contains(name) else { throw Failure("The editor did not return a new document") }
    let matching = documents.filter { $0.path.isEmpty && $0.name == name }
    guard matching.count <= 1 else { throw Failure("Ambiguous host creation result") }
    return matching.first
}

func templateWorkbook(file: URL, before: Set<String>, live: [EditorDocument]) throws -> EditorDocument? {
    let stem = file.deletingPathExtension().lastPathComponent
    let matches = live.filter { doc in
        guard doc.path.isEmpty, !before.contains(doc.name), doc.name.hasPrefix(stem) else { return false }
        let suffix = doc.name.utf8.dropFirst(stem.utf8.count)
        return !suffix.isEmpty && suffix.allSatisfy { (48...57).contains($0) }
    }
    guard matches.count <= 1 else { throw Failure("More than one workbook came from this private template") }
    return matches.first
}

/// Without a CG window number, accept only this generation's exact newly created
/// pathless workbook and the AX windows corresponding to its native captions.
func templateWorkbookViewIndices(file: URL, recordedName: String, beforeRestore: [String]?, live: [EditorDocument],
                                 captions: [String], pathlessTitles: [String?]) throws -> [Int] {
    guard file.pathExtension == "xltx", (try? transferToken(file)) != nil, let beforeRestore else {
        throw Failure("Missing workbook creation evidence")
    }
    let previous = Set(beforeRestore.filter { $0.hasPrefix("untitled:") }.map { String($0.dropFirst(9)) })
    guard let workbook = try templateWorkbook(file: file, before: previous, live: live), workbook.name == recordedName else {
        throw Failure("Cannot identify the original recovered workbook")
    }
    if captions.count == 1, pathlessTitles.contains(recordedName) {
        return try untitledCaptionIndices([recordedName], titles: pathlessTitles)
    }
    // Excel adds :1, :2, ... when a workbook has multiple views.
    guard captions.allSatisfy({ caption in
        if caption == recordedName { return true }
        let prefix = recordedName + ":"
        let suffix = caption.utf8.dropFirst(prefix.utf8.count)
        return caption.hasPrefix(prefix) && !suffix.isEmpty && suffix.allSatisfy { (48...57).contains($0) }
    }) else { throw Failure("Workbook view captions do not identify the recovered workbook") }
    return try untitledCaptionIndices(captions, titles: pathlessTitles)
}

private func sameEditorPath(_ lhs: String, _ rhs: String) -> Bool {
    if lhs == rhs { return true }
    guard let a = editorDocumentURL(lhs), let b = editorDocumentURL(rhs) else { return false }
    return a == b
}

func namedEditorDocument(_ path: String, live: [EditorDocument], reopen: (String) async throws -> EditorDocument) async throws -> EditorDocument {
    let matches = live.filter { sameEditorPath($0.path, path) }
    guard !path.isEmpty, matches.count <= 1 else { throw Failure("Ambiguous original document") }
    if let document = matches.first { return document }
    let document = try await reopen(path)
    guard sameEditorPath(document.path, path) else { throw Failure("The editor opened a different original") }
    return document
}

final class VerifiedCaptureCache {
    private let lock = NSLock()
    private var verified: [String: (size: UInt64, modified: Date?)] = [:]

    func contains(_ path: String, size: UInt64, modified: Date?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let cached = verified[path] else { return false }
        return cached.size == size && cached.modified == modified
    }

    func record(_ path: String, size: UInt64, modified: Date?) {
        lock.lock()
        defer { lock.unlock() }
        verified[path] = (size, modified)
    }
}

private final class EditorAdapter {
    let app: Office
    let ext: String
    private let scriptSource: String
    private var scriptSession: EditorScriptSession?
    let seed: URL
    private var loadedSeed: Data?
    let retryInventory: Bool
    private let verifiedCaptures = VerifiedCaptureCache()

    init(_ app: Office, retryInventory: Bool = true) throws {
        self.retryInventory = retryInventory
        let kind: String, capture: String, fragment: String
        let collection: String, windowKind: String, addWindow: String, marked: String, openWorkbook: String
        switch app {
        case .word:
            ext = "docx"; kind = "document"
            collection = "windows"; windowKind = "window"
            addWindow = "error \"Cannot recreate this editor view\""
            marked = "error \"Expected PowerPoint\""
            openWorkbook = "error \"Expected Excel\""
            fragment = "set payloadRows to {{content of text object of matched as text}}"
            capture = "save as matched file name outputPath file format format document add to recent files false"
        case .excel:
            ext = "xlsx"; kind = "workbook"
            collection = "windows"; windowKind = "window"
            addWindow = """
            if (count windows of f) is not (addAtText as integer) then error "Workbook windows changed"
            new window on workbook f
            """
            marked = "error \"Expected PowerPoint\""
            openWorkbook = "open workbook workbook file name workbookTarget update links do not update links"
            fragment = """
            set payloadRows to {}
            repeat with sheetIndex from 1 to count worksheets of matched
                set ws to worksheet sheetIndex of matched
                set usedCells to used range of ws
                set startRow to first row index of usedCells
                set startColumn to first column index of usedCells
                set widthInCells to count columns of usedCells
                set valuesRead to value2 of usedCells
                set valuesRead to my fragmentMatrix(valuesRead, widthInCells)
                set formulaRead to {}
                try
                    set formulaRead to my fragmentMatrix(formula of usedCells, widthInCells)
                end try
                set grid to {}
                repeat with rowNum from 1 to count valuesRead
                    set dataRow to item rowNum of valuesRead
                    set formulasInRow to {}
                    if rowNum ≤ (count formulaRead) then set formulasInRow to item rowNum of formulaRead
                    if class of dataRow is not list then set dataRow to {dataRow}
                    if class of formulasInRow is not list then set formulasInRow to {formulasInRow}
                    set entries to {}
                    repeat with colNum from 1 to count dataRow
                        set v to item colNum of dataRow
                        set entry to my fragmentCellValue(v)
                        -- Excel returns the literal itself as Formula for a constant.
                        -- If formula identity is unavailable, keep its typed value.
                        try
                            set candidate to item colNum of formulasInRow
                            if class of candidate is text and candidate starts with "=" then
                                if has formula of cell colNum of row rowNum of usedCells then set entry to entry & {cellFormula:candidate}
                            end if
                        end try
                        set end of entries to entry
                    end repeat
                    set end of grid to entries
                end repeat
                set end of payloadRows to {sheetName:name of ws as text, firstRow:startRow, firstColumn:startColumn, cellRows:grid}
            end repeat
            """
            capture = "save workbook as matched filename outputPath file format Excel XML file format"
        case .powerpoint:
            ext = "pptx"; kind = "presentation"
            collection = "document windows"; windowKind = "document window"
            addWindow = "error \"Cannot recreate this editor view\""
            marked = """
            set shapeName to "OfficeResumeTransfer_" & token
            set matchedName to ""
            repeat with i from 1 to count presentations
                set deck to presentation i
                set masterRef to slide master of deck
                if exists shape shapeName of masterRef then
                    set markerRef to shape shapeName of masterRef
                    if (content of text range of text frame of markerRef as text) is not token then error "Unexpected marker content"
                    if matchedName is not "" then error "Ambiguous template marker"
                    set matchedName to name of deck as text
                    set matchedMaster to masterRef
                end if
            end repeat
            if matchedName is not "" and ownerName is not "" then
                if matchedName is not ownerName then error "The marker belongs to a different window"
                delete shape shapeName of matchedMaster
                if exists shape shapeName of matchedMaster then error "Could not remove transfer marker"
            end if
            return matchedName
            """
            openWorkbook = "error \"Expected Excel\""
            fragment = """
            set payloadRows to {}
            repeat with slideIndex from 1 to (count slides of matched)
                set slideRef to slide slideIndex of matched
                set slideText to {}
                repeat with shapeIndex from 1 to (count shapes of slideRef)
                    set shapeRef to shape shapeIndex of slideRef
                    try
                        set end of slideText to content of text range of text frame of shapeRef as text
                    end try
                end repeat
                set end of payloadRows to slideText
            end repeat
            """
            capture = "save matched in destinationFile as save as Open XML presentation"
        case .outlook: throw Failure("Expected a document editor")
        }
        guard let script = Bundle.module.url(forResource: "editor", withExtension: "applescript"),
              let seed = Bundle.module.url(forResource: "blank", withExtension: ext, subdirectory: "EditorSeeds") else {
            throw Failure("Missing editor resources")
        }
        self.app = app
        self.seed = seed
        let source = try String(contentsOf: script, encoding: .utf8)
            .replacingOccurrences(of: "__APP__", with: app.rawValue)
            .replacingOccurrences(of: "__OBJECT__", with: kind)
            .replacingOccurrences(of: "__COLLECTION__", with: collection)
            .replacingOccurrences(of: "__WINDOW_KIND__", with: windowKind)
            .replacingOccurrences(of: "__ADD_WINDOW__", with: addWindow)
            .replacingOccurrences(of: "__MARKED__", with: marked)
            .replacingOccurrences(of: "__OPEN_WORKBOOK__", with: openWorkbook)
            .replacingOccurrences(of: "__CAPTURE__", with: capture)
            .replacingOccurrences(of: "__FRAGMENT__", with: fragment)
        scriptSource = source
    }

    private func runScript(_ arguments: [String], timeout: DispatchTimeInterval = .seconds(20)) throws -> Data {
        if scriptSession == nil { scriptSession = try EditorScriptSession(source: scriptSource) }
        guard let scriptSession else { throw Failure("The editor automation session is unavailable") }
        return try scriptSession.run(arguments, timeout: timeout)
    }

    func list() throws -> [EditorDocument] {
        func read() throws -> [EditorDocument] {
            let data = try runScript(["list"])
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[Any]] else { throw Failure("Invalid editor document list") }
            return try rows.map { row in
                guard row.count == 3, let name = row[0] as? String, !name.isEmpty, let path = row[1] as? String,
                      let saved = row[2] as? Bool else { throw Failure("Incomplete editor document identity") }
                return EditorDocument(name: name, path: path, saved: saved)
            }
        }
        return try retryInventory ? retryTransient(read) : read()
    }

    func windowDocuments() throws -> [EditorWindowDocument] {
        try decodeEditorWindowRows(runScript(["window-documents"]), app: app)
    }

    func act(_ verb: String, _ document: EditorDocument, _ extra: [String] = []) throws {
        _ = try runScript([verb, document.name, document.path] + extra)
    }

    func saveNamed(_ documents: [EditorDocument], instance: EditorInstance) throws -> [String?] {
        guard documents.count > 1 else {
            return try documents.map { document in
                do {
                    try retryTransient { try act("save", document) }
                    return nil
                }
                catch is CancellationError { throw CancellationError() }
                catch { return error.localizedDescription }
            }
        }
        let arguments = ["save-named-batch"] + documents.flatMap { [$0.name, $0.path] }
        let data = try runScript(arguments, timeout: .seconds(20 * documents.count + 5))
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[Any]], rows.count == documents.count else {
            throw Failure("The editor returned incomplete save results.")
        }
        return try zip(documents, rows).map { document, row in
            try Task.checkCancellation()
            guard row.count == 3, let saved = row[0] as? Bool, let detail = row[1] as? String,
                  let quickFailure = row[2] as? Bool else { throw Failure("Invalid editor save result.") }
            if saved { return nil }
            guard quickFailure, !isNonTransientFailure(Failure(detail)),
                  (try? EditorInstance(app)) == instance else { return detail }
            do {
                try act("save", document)
                return nil
            } catch is CancellationError { throw CancellationError() }
            catch { return error.localizedDescription }
        }
    }

    func captureFragment(_ doc: EditorDocument, to output: URL) throws {
        let data = try runScript(["fragment", doc.name, doc.path])
        try editorFragmentPackage(app, payload: data, seed: seed, output: output)
    }

    func open(_ url: URL) async throws { try await open([url]) }

    func open(_ urls: [URL]) async throws {
        guard let bundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.rawValue) else { throw Failure("Editor unavailable") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        _ = try await NSWorkspace.shared.open(urls, withApplicationAt: bundle, configuration: config)
    }

    func wait(_ predicate: ([EditorDocument]) throws -> EditorDocument?) async throws -> EditorDocument {
        if let document = try predicate(list()) { return document }
        guard let process = app.running, !process.isTerminated else { throw Failure("The editor closed during recovery.") }
        let arrival = await EditorWindowArrival(process: process)
        let document = try await arrival.observe({
            guard !process.isTerminated else { throw Failure("The editor closed during recovery.") }
            return try predicate(list())
        }, until: { $0 != nil })
        guard let document else { throw Failure("Editor did not expose the expected document") }
        return document
    }

    func exact(_ url: URL) async throws -> EditorDocument {
        try await wait { items in items.first { $0.path == url.path } }
    }

    func openCloudBatch(_ originals: [URL], process: NSRunningApplication) async throws {
        try Task.checkCancellation()
        if app == .excel {
            _ = try runScript(["queue-workbooks"] + originals.map(\.absoluteString))
            return
        }
        let actions = originals.compactMap { editorOpenURL($0, app: app) }
        guard !actions.isEmpty, let bundle = process.bundleURL else { throw Failure("Editor is unavailable for these documents.") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.promptsUserIfNeeded = false
        _ = try await NSWorkspace.shared.open(actions, withApplicationAt: bundle, configuration: config)
    }

    struct WindowSnapshot {
        let app: Office
        let window: AXUIElement
        let frame: Window
        var file: URL? { frame.file }
        let title: String?

        func matches(_ document: EditorDocument) -> Bool {
            if let file {
                guard !document.path.isEmpty else { return false }
                if file.isFileURL { return file.path == document.path }
                return editorDocumentURL(document.path) == file
            }
            return editorCaptionMatches(title, name: document.name, app: app)
        }
    }

    func windowSnapshot() -> [WindowSnapshot] {
        guard let process = app.running, let views = try? windows(process) else { return [] }
        return views.map { view in
            let (frame, caption) = readEditorView(view)
            return WindowSnapshot(app: app, window: view, frame: frame, title: caption)
        }
    }

    func window(_ document: EditorDocument) -> AXUIElement? {
        let matches = windowSnapshot().filter { $0.matches(document) }
        return matches.count == 1 ? matches[0].window : nil
    }

    func identity(_ document: EditorDocument) -> LiveWindow? {
        guard let process = app.running, let launch = process.launchDate, let view = window(document) else { return nil }
        return windowNumber(view, process: process, launch: launch)
    }

    func view(_ identity: LiveWindow?) throws -> AXUIElement? {
        guard let identity, let process = app.running, let launch = process.launchDate else { return nil }
        return try windows(process).first { windowNumber($0, process: process, launch: launch) == identity }
    }

    /// Office enumerates the views belonging to this specific document. An AX title
    /// is used for placement only after the native captions have identified its owner.
    func untitledCaptions(_ name: String, addAt count: Int? = nil) throws -> [String] {
        if count != nil {
            guard app == .excel else { throw Failure("Cannot recreate this editor view") }
        }
        let data = try runScript(["untitled-captions", name, count.map(String.init) ?? ""])
        return try JSONDecoder().decode([String].self, from: data)
    }

    func captionedSnapshots(_ captions: [String]) throws -> [WindowSnapshot] {
        let pathless = windowSnapshot().filter { $0.file == nil }
        let indices = try untitledCaptionIndices(captions, titles: pathless.map(\.title))
        return indices.map { pathless[$0] }
    }

    func restoredView(_ item: EditorItem, instance: EditorInstance, temp: URL) throws -> AXUIElement {
        if let existing = try view(item.newWindow) { return existing }
        guard item.restoreStarted == instance, let name = item.newName, let process = app.running else {
            throw Failure("Cannot verify the recovered document window")
        }
        if app != .excel {
            guard item.newWindow == nil, try list().filter({ $0.path.isEmpty && $0.name == name }).count == 1 else {
                throw Failure("Cannot verify the recovered document window")
            }
            if let captions = try? untitledCaptions(name), let matched = (try? captionedSnapshots(captions))?.first?.window {
                return matched
            }
            let doc = EditorDocument(name: name, path: "", saved: false)
            if let matched = window(doc) { return matched }
            return try confirmedEditorWindow(item.newWindow, find: view)
        }
        let live = try list()
        let captions = try untitledCaptions(name)
        let pathless = try windows(process).compactMap { view -> (view: AXUIElement, title: String?)? in
            let attrs = readWindowAttributes(view)
            guard attrs.document.flatMap(parseLocalDocumentURL) == nil else { return nil }
            return (view, attrs.title)
        }
        let ids = try templateWorkbookViewIndices(file: transferURL(item, host: self, temp: temp), recordedName: name,
                                                 beforeRestore: item.beforeRestore, live: live, captions: captions,
                                                 pathlessTitles: pathless.map(\.title))
        guard let first = ids.first else { throw Failure("Missing recovered workbook view") }
        return pathless[first].view
    }

    func restoreAdditionalViews(_ item: EditorItem, name: String, anchor: AXUIElement) throws {
        let needed = item.untitledViewCount ?? 1 // Older inventories stored a single view.
        guard needed > 0 else { throw Failure("Could not identify the original document's views") }
        guard needed > 1 else { return }
        guard let frames = item.untitledFrames, frames.count == needed else { throw Failure("The original views are ambiguous") }
        var captions = try untitledCaptions(name)
        while true {
            let views = try captionedSnapshots(captions).map(\.window)
            guard views.contains(where: { CFEqual($0, anchor) }) else {
                throw Failure("The original restored window no longer belongs to this document")
            }
            if try !needsAdditionalUntitledView(app, captured: needed, live: captions.count) {
                for (win, frame) in zip(views, frames) { try place(win, frame) }
                return
            }
            let previous = captions.count
            captions = try untitledCaptions(name, addAt: previous)
            guard captions.count == previous + 1 else { throw Failure("The new workbook view is unconfirmed") }
        }
    }

    func markedPresentation(_ file: URL, clearFrom owner: String? = nil) throws -> String? {
        let token = try transferToken(file)
        let data = try runScript(["marked-presentation", token, owner ?? ""])
        let name = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        return name.isEmpty ? nil : name
    }

    private func seedContents() throws -> Data {
        if let loadedSeed { return loadedSeed }
        let data = try Data(contentsOf: seed)
        loadedSeed = data
        return data
    }

    func isCaptured(_ file: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? UInt64, size > 0 else { return false }
        let modified = attrs[.modificationDate] as? Date
        if verifiedCaptures.contains(file.path, size: size, modified: modified) { return true }
        guard let contents = try? Data(contentsOf: file, options: .mappedIfSafe),
              let seed = try? seedContents(), !contents.isEmpty, contents != seed,
              (try? editorTool("/usr/bin/unzip", ["-tqq", file.path])) != nil else { return false }
        verifiedCaptures.record(file.path, size: size, modified: modified)
        return true
    }

    func capture(_ doc: EditorDocument, to file: URL) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: file.path) {
            guard try Data(contentsOf: file) == seedContents() else { throw Failure("An earlier capture requires reconciliation") }
        } else {
            try fm.copyItem(at: seed, to: file)
        }
        try await open(file)
        let grant = try await exact(file)
        try act("close-seed", grant)
        // Excel asks before overwriting. Its sandbox grant survives removing our own blank file.
        if app == .excel { try fm.removeItem(at: file) }
        try act("capture", doc, [file.path])
        _ = try await exact(file)
        guard isCaptured(file) else { throw Failure("The native capture was incomplete") }
    }
}

private let cloudURLAllowedCharacters: CharacterSet = {
    var set = CharacterSet(charactersIn: UnicodeScalar(0x21)!...UnicodeScalar(0x7E)!)
    set.remove(charactersIn: "|\"<> ")
    return set
}()

private let bootVolumeName: String? = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName

/// Resolve a classic HFS colon-delimited path (e.g. "Macintosh HD:Users:me:Doc.docx")
/// returned by Office Apple Events into a standardized local file URL without spawning osascript.
func resolveHFSPath(_ path: String, bootVolume: String? = bootVolumeName) -> URL? {
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("://"), path.contains(":") else { return nil }
    let parts = path.split(separator: ":", omittingEmptySubsequences: false).map {
        String($0).replacingOccurrences(of: "/", with: ":")
    }
    guard parts.count >= 2, let volume = parts.first, !volume.isEmpty else { return nil }
    let tail = parts.dropFirst().filter { !$0.isEmpty }
    guard !tail.isEmpty else { return nil }
    if let bootVolume, volume == bootVolume {
        return URL(fileURLWithPath: "/" + tail.joined(separator: "/")).standardizedFileURL
    }
    let mounted = "/Volumes/" + volume
    if FileManager.default.fileExists(atPath: mounted) {
        return URL(fileURLWithPath: mounted + "/" + tail.joined(separator: "/")).standardizedFileURL
    }
    return nil
}

func editorDocumentURL(_ path: String) -> URL? {
    if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
    if let hfs = resolveHFSPath(path) { return hfs }
    let parsed: URL?
    if let direct = URL(string: path) {
        parsed = direct
    } else if path.hasPrefix("https://"),
              let encoded = path.addingPercentEncoding(withAllowedCharacters: cloudURLAllowedCharacters) {
        parsed = URL(string: encoded)
    } else {
        parsed = nil
    }
    guard let url = parsed else { return nil }
    if url.isFileURL {
        guard url.path.hasPrefix("/"), url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
        return url.standardizedFileURL
    }
    guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil,
          !url.absoluteString.lowercased().contains("%7c"), !url.absoluteString.contains("|") else { return nil }
    return url
}

func editorOpenURL(_ original: URL, app: Office) -> URL? {
    guard !original.isFileURL, let document = editorDocumentURL(original.absoluteString) else { return nil }
    let scheme: String
    switch app {
    case .word: scheme = "ms-word"
    case .excel: scheme = "ms-excel"
    case .powerpoint: scheme = "ms-powerpoint"
    case .outlook: return nil
    }
    // Escape only the Office delimiters here. Foundation otherwise escapes the
    // nested https colon, and Office treats the document as a malformed file path.
    return URL(string: scheme + ":ofe%7Cu%7C" + document.absoluteString)
}

func editorWindowURL(_ view: AXUIElement) -> URL? {
    guard let path = attribute(view, kAXDocumentAttribute) as? String else { return nil }
    return editorDocumentURL(path)
}

private func editorAllowedExtensions(for app: Office) -> [String] {
    switch app {
    case .word: return ["doc", "docx", "docm", "dot", "dotx", "dotm", "rtf", "odt", "txt"]
    case .excel: return ["xls", "xlsx", "xlsm", "xlsb", "xlt", "xltm", "xltx", "ods", "csv", "tsv"]
    case .powerpoint: return ["ppt", "pptx", "pptm", "pps", "ppsx", "ppsm", "pot", "potx", "potm", "odp"]
    case .outlook: return []
    }
}

private func isSingleFilenameComponent(_ raw: String) -> Bool {
    !raw.isEmpty && raw != "." && raw != ".." && !raw.contains("/") && !raw.contains(":") && !raw.contains("\\") && !raw.contains("\0")
}

private func cloudDirectoryMatches(_ directory: URL, document: URL) -> Bool {
    guard let parent = URLComponents(url: directory, resolvingAgainstBaseURL: false),
          let file = URLComponents(url: document, resolvingAgainstBaseURL: false),
          parent.host?.lowercased() == file.host?.lowercased(),
          (parent.port ?? 443) == (file.port ?? 443) else { return false }
    // Compare decoded components individually so an escaped slash cannot change the hierarchy.
    func components(_ url: URLComponents) -> [String] {
        var parts = url.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts.map { $0.removingPercentEncoding ?? String($0) }
    }
    return components(parent) == Array(components(file).dropLast())
}

private func editorDocumentFilenameMatches(_ name: String, url: URL, app: Office) -> Bool {
    let last = url.lastPathComponent
    if last == name { return true }
    let filename = last as NSString
    return editorAllowedExtensions(for: app).contains(filename.pathExtension.lowercased())
        && filename.deletingPathExtension == name
}

private func editorCaptionMatches(_ caption: String?, name: String, app: Office) -> Bool {
    guard let caption else { return false }
    let allowedExtensions = editorAllowedExtensions(for: app)
    guard !allowedExtensions.isEmpty else { return false }
    let filename = name as NSString
    let base = allowedExtensions.contains(filename.pathExtension.lowercased()) ? filename.deletingPathExtension : name
    func matches(_ text: String) -> Bool {
        if caption == text || caption.hasPrefix(text + " — ") || caption.hasPrefix(text + "  -  ") { return true }
        guard caption.hasPrefix(text + ":") else { return false }
        let suffix = caption.dropFirst(text.count + 1)
        let number = suffix.prefix(while: { $0.isASCII && $0.isNumber })
        let tail = suffix.dropFirst(number.count)
        return !number.isEmpty && (tail.isEmpty || tail.hasPrefix(" — ") || tail.hasPrefix("  -  "))
    }
    return matches(name) || (base != name && matches(base))
}

enum EditorDocumentLocation: Equatable {
    case named(URL)
    case untitled
    case unresolved
}

struct EditorWindowDocument {
    let name: String
    let location: EditorDocumentLocation

    init(_ app: Office, name: String, parent: String, fullName: String) {
        self.name = name
        guard !parent.isEmpty else {
            location = fullName.isEmpty || (isSingleFilenameComponent(fullName) && fullName == name) ? .untitled : .unresolved
            return
        }
        let directory = editorDocumentURL(parent)
        let candidate = editorDocumentURL(fullName) ?? {
            guard isSingleFilenameComponent(fullName), let directory, directory.isFileURL else { return nil }
            return directory.appendingPathComponent(fullName, isDirectory: false)
        }()
        guard let url = candidate, !url.hasDirectoryPath, editorDocumentFilenameMatches(name, url: url, app: app) else {
            location = .unresolved
            return
        }
        // A cloud full name and a local File Provider parent can describe the same document.
        if let directory, url.isFileURL == directory.isFileURL {
            let matches = url.isFileURL
                ? url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path
                : cloudDirectoryMatches(directory, document: url)
            guard matches else {
                location = .unresolved
                return
            }
        }
        location = .named(url)
    }

    func matches(_ caption: String, app: Office) -> Bool {
        if editorCaptionMatches(caption, name: name, app: app) { return true }
        guard case .named(let url) = location, url.lastPathComponent != name else { return false }
        return editorCaptionMatches(caption, name: url.lastPathComponent, app: app)
    }
}

// Bulk document properties resolve all local POSIX/HFS, cloud, and untitled paths in constant IPCs
// regardless of hidden file extensions or duplicate basenames in different directories.
func editorWindowDocuments(_ app: Office, names: [String], parentPaths: [String], fullNames: [String],
                           confirmedNames: [String]) throws -> [EditorWindowDocument] {
    guard names == confirmedNames, names.count == parentPaths.count, names.count == fullNames.count,
          !names.contains("") else { throw Failure("Editor document list changed during read") }
    return zip(names, zip(parentPaths, fullNames)).map { name, pair in
        let (parent, raw) = pair
        return EditorWindowDocument(app, name: name, parent: parent, fullName: raw)
    }
}

func decodeEditorWindowRows(_ data: Data, app: Office) throws -> [EditorWindowDocument] {
    try JSONDecoder().decode([[String]].self, from: data).map { row in
        guard row.count == 3, !row[0].isEmpty else { throw Failure("Incomplete editor window inventory") }
        return EditorWindowDocument(app, name: row[0], parent: row[1], fullName: row[2])
    }
}

private func directEditorDocuments(_ app: Office, process: NSRunningApplication) throws -> [EditorWindowDocument] {
    let kind: OSType, fullName: OSType, parentPath: OSType
    switch app {
    case .word: (kind, fullName, parentPath) = (cDocument, 0x31353031, 0x46545063)
    case .excel: (kind, fullName, parentPath) = (0x58313431, 0x31373733, 0x31323839)
    case .powerpoint: (kind, fullName, parentPath) = (0x70707450, 0x664e616d, 0x41507468)
    case .outlook: return []
    }
    let target = NSAppleEventDescriptor(processIdentifier: process.processIdentifier)
    let documents = try officeObjectSpecifier(kind, UInt32(formAbsolutePosition),
        NSAppleEventDescriptor(enumCode: UInt32(kAEAll)), in: .null())
    func read(_ propertyCode: OSType, of container: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let property = try officeObjectSpecifier(cProperty, UInt32(formPropertyID),
            NSAppleEventDescriptor(typeCode: propertyCode), in: container)
        let event = NSAppleEventDescriptor(eventClass: kAECoreSuite, eventID: kAEGetData,
            targetDescriptor: target, returnID: -1, transactionID: 0)
        event.setParam(property, forKeyword: keyDirectObject)
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
        guard (reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0) == 0,
              let result = reply.paramDescriptor(forKeyword: keyDirectObject)
        else { throw Failure("The editor could not identify its open documents") }
        return result
    }
    func readString(_ descriptor: NSAppleEventDescriptor?) throws -> String {
        guard let descriptor, [typeUnicodeText, typeUTF8Text, typeChar, typeUTF16ExternalRepresentation].contains(descriptor.descriptorType),
              let value = descriptor.stringValue else { throw Failure("Unreadable editor document property") }
        return value
    }
    func strings(_ property: OSType) throws -> [String] {
        let list = try read(property, of: documents)
        guard list.descriptorType == typeAEList else { throw Failure("Incomplete editor inventory") }
        return try (0..<list.numberOfItems).map { try readString(list.atIndex($0 + 1)) }
    }
    let names = try strings(pName)
    let parentPaths = try strings(parentPath)
    let fullNames = try strings(fullName)
    let confirmed = try strings(pName)
    return try editorWindowDocuments(app, names: names, parentPaths: parentPaths, fullNames: fullNames, confirmedNames: confirmed)
}

struct EditorWindowCapture {
    let windows: [Window]
    let incomplete: Bool

    // An interrupted read proves additions, but cannot establish which older windows closed.
    func reconciling(with previous: [Window]) -> [Window] {
        guard incomplete else { return windows }
        var available = Dictionary(grouping: previous.indices, by: { previous[$0].file })
        var matched = Set<Int>()
        var withoutGeometryMatch: [URL] = []
        for window in windows {
            guard let file = window.file else { continue }
            let placements = (available[file] ?? []).filter {
                window.position != nil && previous[$0].position == window.position && previous[$0].size == window.size
            }
            if let index = placements.first(where: { previous[$0].minimized == window.minimized }) ?? placements.first {
                matched.insert(index)
                available[file]?.removeAll { $0 == index }
            } else {
                withoutGeometryMatch.append(file)
            }
        }
        // Reserve all known placements before matching a moved or unmeasurable view by count.
        for file in withoutGeometryMatch {
            if let index = available[file]?.popLast() { matched.insert(index) }
        }
        return windows + previous.indices.filter { !matched.contains($0) }.map { previous[$0] }
    }
}

// Keep the title and document from the same AX read. A window may be gone
// by the time the editor replies with its OneDrive URL.
func readEditorView(_ view: AXUIElement) -> (window: Window, caption: String?) {
    let attrs = readWindowAttributes(view)
    let window = Window(file: attrs.document.flatMap(editorDocumentURL),
                        position: attrs.position, size: attrs.size, minimized: attrs.minimized)
    return (window, attrs.title)
}

struct NamedEditorLayoutIdentity {
    let app: Office
    var documents: [EditorDocument]
    let files: Set<URL>
    var readDocuments: (() throws -> [EditorDocument])? = nil

    func boundFrame(_ frame: Window, caption: String?) -> Window {
        guard frame.file == nil, let caption else { return frame }
        let matches = documents.filter { editorCaptionMatches(caption, name: $0.name, app: app) }
        guard matches.count == 1, let item = matches.first, let file = editorDocumentURL(item.path),
              files.contains(file) else { return frame }
        var identified = frame
        identified.file = file
        return identified
    }
}

func captureEditorWindows(_ app: Office, views: [AXUIElement], process: NSRunningApplication) async -> EditorWindowCapture {
    let observations = views.map(readEditorView)
    let resolved = observations.map(\.window)
    guard resolved.contains(where: { $0.file == nil }) else {
        return EditorWindowCapture(windows: resolved, incomplete: process.isTerminated)
    }
    let permitted = await MainActor.run { AutomationSetup().probe } (process.processIdentifier, false)
    guard permitted == .allowed else {
        // Without Automation permission, unresolved windows (e.g. OneDrive docs) cannot be ruled out.
        return EditorWindowCapture(windows: resolved.filter { $0.file != nil }, incomplete: true)
    }
    func sameProcess() -> Bool { !process.isTerminated && app.running?.processIdentifier == process.processIdentifier }
    var documents: [EditorWindowDocument]?
    if sameProcess() {
        documents = try? directEditorDocuments(app, process: process)
        if documents == nil, sameProcess() {
            documents = try? EditorAdapter(app, retryInventory: false).windowDocuments()
        }
    }
    // Two different files can have the same name. A caption from a window that disappeared
    // during the native read must never acquire the replacement window's path.
    if documents != nil {
        guard sameProcess(), let current = try? windows(process), Set(current) == Set(views) else {
            return EditorWindowCapture(windows: resolved.filter { $0.file != nil }, incomplete: true)
        }
    }
    return resolveEditorWindows(app, observations: observations, documents: documents)
}

func resolveEditorWindows(_ app: Office, observations: [(window: Window, caption: String?)],
                          documents: [EditorWindowDocument]?) -> EditorWindowCapture {
    var entries: [Window] = []
    var incomplete = documents == nil
    for (var window, caption) in observations {
        if window.file == nil {
            guard let caption, let documents else { incomplete = true; continue }
            let matches = documents.filter { $0.matches(caption, app: app) }
            guard matches.count == 1 else { incomplete = true; continue }
            switch matches[0].location {
            case .named(let url): window.file = url
            case .untitled: continue
            case .unresolved: incomplete = true; continue
            }
        }
        entries.append(window)
    }
    return EditorWindowCapture(windows: entries, incomplete: incomplete)
}

func beginNamedEditorCheckpoint(_ app: Office, views: [Window], metrics: RecoveryMetrics? = nil) async throws -> HostOperation<Int> {
    let paths = Set(views.compactMap(\.file))
    guard !paths.isEmpty else {
        return .finished(views.count)
    }
    let host = try EditorAdapter(app, retryInventory: false)
    let process = try await runningEditor(app)
    let automation = EditorRecoveryAutomation(process: process)
    let (opened, inventory, placed, identity) = try await restoreNamedEditorFiles(
        host, process: process, views: views, automation: automation, metrics: metrics
    )
    let restored = views.filter { $0.file.map(opened.contains) == true }
    let skipped = paths.subtracting(opened).count + views.filter { $0.file == nil }.count
    let pending = pendingNamedLayout(restored, placed: placed)
    if pending.count < restored.count { metrics?.addWindows(WindowRestoreCounts(placed: restored.count - pending.count)) }
    return try await beginNamedWindowLayout(app: app, savedWindows: pending,
                                       process: process, inventory: inventory, identity: identity, metrics: metrics) {
        skipped
    }
}

private func runningEditor(_ app: Office) async throws -> NSRunningApplication {
    let running = app.running.flatMap { $0.isTerminated ? nil : $0 }
    if let process = running, process.isFinishedLaunching, process.launchDate != nil {
        return process
    }
    // A Workspace open can finish as soon as the process starts, before an
    // updated Office app can serve an Accessibility inventory.
    let pid = try await AutomationSetup().prepareRunningHost(app, capturedPID: running?.processIdentifier)
    guard let process = app.running, process.processIdentifier == pid,
          !process.isTerminated, process.launchDate != nil else {
        throw Failure("The editor relaunched before recovery.")
    }
    return process
}

// Local document opens and AX layout don't require Apple Events consent.
private final class EditorRecoveryAutomation {
    let process: NSRunningApplication
    private let probe: (pid_t) async -> AutomationAccess
    private var access: AutomationAccess?
    var allowed: Bool { access == .allowed }

    init(process: NSRunningApplication, probe: ((pid_t) async -> AutomationAccess)? = nil) {
        self.process = process
        self.probe = probe ?? { await AutomationSetup().probe($0, false) }
    }

    func require() async throws {
        try Task.checkCancellation()
        guard !process.isTerminated else { throw Failure("The editor closed during recovery.") }
        if access == nil { access = await probe(process.processIdentifier) }
        try Task.checkCancellation()
        guard !process.isTerminated else { throw Failure("The editor closed during recovery.") }
        guard allowed else {
            throw Failure("Automation: " + (access?.label ?? "Editor Automation is unavailable."))
        }
    }
}

private func restoreNamedEditorFiles(_ host: EditorAdapter, process: NSRunningApplication,
                                     views: [Window], layoutViews: [Window]? = nil,
                                     automation: EditorRecoveryAutomation, metrics: RecoveryMetrics? = nil) async throws
-> (opened: Set<URL>, inventory: [ObservedNamedView<AXUIElement>], placed: [URL: Window], identity: NamedEditorLayoutIdentity?) {
    let files = views.compactMap(\.file)
    guard !files.isEmpty else { return ([], [], [:], nil) }
    var captured: [(view: AXUIElement, window: Window, caption: String?)] = []
    var native: [EditorDocument] = []
    var arrival: EditorWindowArrival?
    func readViews() throws -> [(view: AXUIElement, window: Window, caption: String?)] {
        try windows(process).map {
            let (window, caption) = readEditorView($0)
            return ($0, window, caption)
        }
    }
    func inventory(allowIncomplete: Bool = false) throws -> Set<URL> {
        guard !process.isTerminated else { throw Failure("The editor closed during recovery.") }
        do { captured = try readViews() }
        catch where allowIncomplete && !process.isTerminated {
            return []
        }
        let identified = Set(captured.compactMap { $0.window.file })
        native = []
        if automation.allowed, captured.contains(where: { $0.window.file == nil }), !Set(files).isSubset(of: identified) {
            do { native = try host.list() }
            catch where allowIncomplete && !process.isTerminated {
                // A window can arrive while the document collection is changing.
                // Keep confirmed AX identities and let the window events complete the batch.
            }
        }
        return identified.union(native.compactMap { editorDocumentURL($0.path) })
    }
    func observe(_ requested: Set<URL>) async throws -> Set<URL> {
        func read() throws -> Set<URL> { try inventory(allowIncomplete: true) }
        if arrival == nil { arrival = await EditorWindowArrival(process: process) }
        guard let arrival else { return try read() }
        return try await arrival.observe(read, until: { requested.isSubset(of: $0) })
    }
    func openLocal(_ urls: [URL]) async throws {
        guard !process.isTerminated else { throw Failure("The editor closed during recovery.") }
        let available = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !available.isEmpty { try await host.open(available) }
    }
    let opened = try await replayNamedEditorFiles(files, inventory: { try inventory() }, waitForInventory: {
        guard !process.isTerminated else { throw Failure("The editor closed during recovery.") }
        if arrival == nil { arrival = await EditorWindowArrival(process: process) }
        try await arrival?.waitForChange(timeout: .seconds(5))
    }, openLocal: openLocal, openCloud: {
        try await automation.require()
        try await host.openCloudBatch($0, process: process)
    }, confirm: observe, retry: { unresolved in
        // AX can lag behind the native document inventory. Read it once before
        // reissuing any opens, then confirm the remaining windows as one batch.
        try await automation.require()
        let nativeOpen = Set(try host.list().compactMap { editorDocumentURL($0.path) })
        let missing = unresolved.filter { !nativeOpen.contains($0) }
        let local = missing.filter(\.isFileURL)
        let cloud = missing.filter { !$0.isFileURL }
        if !local.isEmpty {
            do { try await openLocal(local) }
            catch is CancellationError { throw CancellationError() }
            catch { /* The cloud batch still needs its chance to open. */ }
        }
        if !cloud.isEmpty { try await host.openCloudBatch(cloud, process: process) }
    }, metrics: metrics)
    try Task.checkCancellation()
    let requested = Set(files)
    metrics?.addWindows(WindowRestoreCounts(opened: opened.intersection(requested).count,
                                            unopened: requested.subtracting(opened).count))
    let layoutStarted = ContinuousClock.now
    defer { metrics?.add(\.layout, since: layoutStarted) }
    let frames = layoutViews ?? views
    let viewCounts = Dictionary(grouping: frames.compactMap(\.file), by: { $0 }).mapValues(\.count)
    let nativeByFile = Dictionary(grouping: native, by: { editorDocumentURL($0.path) })
    if !process.isTerminated, viewCounts.keys.contains(where: { file in
        guard !file.isFileURL, opened.contains(file), let docs = nativeByFile[file],
              docs.count == 1, let doc = docs.first else { return false }
        return !captured.contains {
            $0.window.file == file || ($0.window.file == nil && editorCaptionMatches($0.caption, name: doc.name, app: host.app))
        }
    }), let refreshed = try? readViews() {
        // The native confirmation can finish after AX took its snapshot. Reuse
        // one newer inventory for all of the confirmed files awaiting layout.
        captured = refreshed
    }
    var placed: [URL: Window] = [:]
    for frame in frames {
        guard let file = frame.file, opened.contains(file), viewCounts[file] == 1,
              let docs = nativeByFile[file], docs.count == 1, let doc = docs.first else { continue }
        // Keep the native caption fallback for cloud windows whose AXDocument is empty.
        guard !captured.contains(where: { $0.window.file == file }) else { continue }
        let matches = captured.filter { $0.window.file == nil && editorCaptionMatches($0.caption, name: doc.name, app: host.app) }
        guard matches.count == 1, let match = matches.first,
              native.filter({ editorCaptionMatches(match.caption, name: $0.name, app: host.app) }).count == 1 else { continue }
        if !exactFrameMatches(frame, match.window), (try? place(match.view, frame)) == nil { continue }
        placed[file] = frame
    }
    let multipleCloudViews = Set(viewCounts.keys.filter {
        viewCounts[$0, default: 0] > 1 && !$0.isFileURL && opened.contains($0) && nativeByFile[$0]?.count == 1
    })
    let identity = multipleCloudViews.isEmpty ? nil : NamedEditorLayoutIdentity(app: host.app, documents: native,
                                                                                files: multipleCloudViews,
                                                                                readDocuments: host.list)
    let observed = captured.map {
        ObservedNamedView(handle: $0.view, frame: identity?.boundFrame($0.window, caption: $0.caption) ?? $0.window)
    }
    return (opened, observed, placed, identity)
}

func pendingNamedLayout(_ views: [Window], placed: [URL: Window]) -> [Window] {
    guard !placed.isEmpty else { return views }
    let byFile = Dictionary(grouping: views.compactMap(\.file), by: namedLayoutURL)
    return views.filter { frame in
        guard let file = frame.file, byFile[namedLayoutURL(file)]?.count == 1 else { return true }
        return placed[file] != frame
    }
}

func reusableEditorCheckpoint(_ checkpoint: [Window]?, live: [Window], documents: [EditorDocument]) -> [Window]? {
    guard let checkpoint, !checkpoint.isEmpty,
          Dictionary(grouping: checkpoint, by: \.file) == Dictionary(grouping: live, by: \.file),
          documents.allSatisfy({ $0.saved && !$0.path.isEmpty }) else { return nil }
    let files = Set(checkpoint.compactMap(\.file))
    let nativeFiles = documents.compactMap { editorDocumentURL($0.path) }
    guard checkpoint.allSatisfy({ $0.file != nil }), documents.count == nativeFiles.count,
          Set(nativeFiles).count == nativeFiles.count, Set(nativeFiles) == files else { return nil }
    return checkpoint
}

@discardableResult
func prepareEditorSession(_ app: Office, in directory: URL, checkpoint: [Window]? = nil,
                          liveWindows: [Window]? = nil) async throws -> [Window]? {
    let host = try EditorAdapter(app), instance = try EditorInstance(app)
    let inventoryURL = directory.appendingPathComponent("editor.json")
    var state = FileManager.default.fileExists(atPath: inventoryURL.path)
        ? try EditorInventory.load(directory, app) : EditorInventory(version: 1, app: app, instance: instance, items: [])
    guard state.instance == instance else { throw Failure("Editor relaunched during preparation") }
    let live = try host.list()
    if state.items.isEmpty, let liveWindows,
       let reused = reusableEditorCheckpoint(checkpoint, live: liveWindows, documents: live) {
        state.items = live.map { doc in
            let matching = reused.filter { $0.file == editorDocumentURL(doc.path) }
            return EditorItem(name: doc.name, path: doc.path, frame: matching.count == 1 ? matching[0] : nil, protected: true)
        }
        state.nativeQuit = true
        try state.write(directory, durable: true)
        return reused
    }
    state.nativeQuit = nil
    let views = host.windowSnapshot()
    for doc in live {
        let matched = state.items.firstIndex {
            ($0.path.isEmpty && $0.captureURL(directory, host.ext).path == doc.path)
                || (doc.path.isEmpty ? $0.path.isEmpty && $0.name == doc.name && !$0.closed
                                     : sameEditorPath($0.path, doc.path))
        }
        if let matched {
            // A partial quit may be retried after the user manually reopened a named file.
            if !state.items[matched].path.isEmpty { state.items[matched].path = doc.path }
            state.items[matched].closed = false
        } else {
            let matches = views.filter { $0.matches(doc) }
            let frame = matches.count == 1 ? matches[0].frame : nil
            state.items.append(EditorItem(name: doc.name, path: doc.path, frame: frame))
        }
    }
    try state.write(directory)
    var issues: [String] = []
    var untitledIssue = false
    // Complete independent named saves before any untitled Save As changes
    // the document inventory. A failed original does not block the others.
    var dirtyNamed: [(index: Int, document: EditorDocument)] = []
    for i in state.items.indices {
        let item = state.items[i]
        guard !item.closed, !item.path.isEmpty else { continue }
        guard let doc = live.first(where: { $0.path == item.path }) else {
            if !item.protected { issues.append("\(item.name): Original is no longer open") }
            continue
        }
        if doc.saved { state.items[i].protected = true }
        else { dirtyNamed.append((i, doc)) }
    }
    if !dirtyNamed.isEmpty {
        do {
            guard try EditorInstance(app) == instance else { throw Failure("Editor relaunched during preparation") }
            let receipts = try host.saveNamed(dirtyNamed.map(\.document), instance: instance)
            for (pending, failure) in zip(dirtyNamed, receipts) {
                if let failure { issues.append("\(pending.document.name): \(failure)") }
                else { state.items[pending.index].protected = true }
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            issues += dirtyNamed.map { "\($0.document.name): \(error.localizedDescription)" }
        }
    }
    for i in state.items.indices {
        let item = state.items[i]
        guard item.path.isEmpty, !item.closed else { continue }
        do {
            guard try EditorInstance(app) == instance else { throw Failure("Editor relaunched during preparation") }
            let capture = item.captureURL(directory, host.ext)
            if let rebound = live.first(where: { $0.path == capture.path }), host.isCaptured(capture) {
                try retryTransient { try host.act("save", rebound) }
            } else if let doc = live.first(where: { $0.path.isEmpty && $0.name == item.name }) {
                // Only Excel recreates multi-view untitled workbooks; avoid persisting 0 or mismatched frames.
                if app == .excel, let captions = try? host.untitledCaptions(doc.name), captions.count > 1,
                   let frames = try? host.captionedSnapshots(captions).map(\.frame), frames.count == captions.count {
                    state.items[i].untitledViewCount = captions.count
                    state.items[i].untitledFrames = frames
                } else {
                    state.items[i].untitledViewCount = nil
                    state.items[i].untitledFrames = nil
                }
                state.items[i].originalWindow = host.identity(doc)
                // A native Save As can immediately rebind the source to this UUID.
                try state.write(directory, durable: true)
                try await host.capture(doc, to: capture)
            } else if item.protected && host.isCaptured(capture) {
                continue
            } else { throw Failure("Untitled source is unavailable") }
            state.items[i].protected = true
            try state.write(directory)
        } catch {
            // A partial native capture never authorizes closing the unprotected source.
            if let doc = live.first(where: { $0.path.isEmpty && $0.name == item.name }) {
                let fragment = directory.appendingPathComponent(item.id.uuidString + "-fragment." + host.ext)
                try? host.captureFragment(doc, to: fragment)
            }
            untitledIssue = true
        }
    }
    if untitledIssue { issues.append("Some untitled documents could not be captured.") }
    if issues.isEmpty, state.items.allSatisfy({ $0.protected && !$0.path.isEmpty }) {
        state.nativeQuit = true
    }
    try state.write(directory, durable: true)
    if !issues.isEmpty { throw Failure(issues.joined(separator: "\n")) }
    return nil
}

func closeEditorDocuments(_ app: Office, in directory: URL, process captured: NSRunningApplication? = nil) async throws {
    var state = try EditorInventory.load(directory, app)
    // Launch Services may briefly omit an editor while windows are closing.
    // Keep the exact process captured by Quit Office for every exit check.
    guard let process = captured ?? app.running, !process.isTerminated,
          process.processIdentifier == state.instance.pid, process.launchDate == state.instance.launch else {
        throw Failure("Editor relaunched before quit")
    }
    let host = try EditorAdapter(app)
    var issues: [String] = []
    var untitledIssue = false
    let initial = Dictionary(grouping: try host.list(), by: \.path)
    guard !process.isTerminated else { throw Failure("Editor closed before quit verification") }
    if state.nativeQuit == true {
        let expected = Set(state.items.map(\.path))
        guard Set(initial.keys).isSubset(of: expected),
              initial.values.allSatisfy({ $0.count == 1 }) else {
            throw Failure("The documents changed after checkpoint capture.")
        }
        // Native Quit can close the entire verified editor in one command. If an
        // original was edited again, use the normal protected save and close path.
        if initial.values.allSatisfy({ $0[0].saved }) { return }
    }
    for i in state.items.indices where !state.items[i].closed {
        let item = state.items[i]
        do {
            guard !process.isTerminated else { throw Failure("Editor closed before document verification") }
            guard item.protected else { throw Failure("Document has no completed save") }
            let capture = item.captureURL(directory, host.ext)
            let path = item.path.isEmpty ? capture.path : item.path
            let matches = initial[path] ?? []
            guard matches.count <= 1 else { throw Failure("Ambiguous document path before close") }
            if let live = matches.first {
                if item.path.isEmpty && !host.isCaptured(capture) { throw Failure("Capture is unavailable") }
                try retryTransient { try host.act("close", live) }
            }
            state.items[i].closed = true
            try state.write(directory)
        } catch {
            if item.path.isEmpty { untitledIssue = true }
            else { issues.append("\(item.name): \(error.localizedDescription)") }
        }
    }
    if untitledIssue { issues.append("Some untitled documents could not be closed individually.") }
    try state.write(directory, durable: true)
    guard !process.isTerminated else { throw Failure("Editor closed before quit verification") }
    if try !host.list().isEmpty { issues.append("Some documents could not be closed individually.") }
    if !issues.isEmpty { throw Failure(issues.joined(separator: "\n")) }
}

/// Change the OOXML package's main content type. The host opens the result as a new,
/// pathless document. All worksheets, slide masters, media and relationships are retained.
func editorTemplate(_ app: Office, package: URL, output: URL, staging: URL, marker: String? = nil) throws {
    let before: String, after: String
    switch app {
    case .excel: before = "spreadsheetml.sheet.main+xml"; after = "spreadsheetml.template.main+xml"
    case .powerpoint: before = "presentationml.presentation.main+xml"; after = "presentationml.template.main+xml"
    default: throw Failure("Unsupported template format")
    }
    let data = try editorTool("/usr/bin/unzip", ["-p", package.path, "\\[Content_Types\\].xml"])
    let xml = String(decoding: data, as: UTF8.self)
    guard xml.components(separatedBy: before).count == 2 else { throw Failure("Unexpected document package type") }
    let fm = FileManager.default
    let work = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: work) }
    let copy = work.appendingPathComponent("transfer.zip")
    try fm.copyItem(at: package, to: copy)
    let types = work.appendingPathComponent("[Content_Types].xml")
    try Data(xml.replacingOccurrences(of: before, with: after).utf8).write(to: types)
    var members = ["[Content_Types].xml"]
    if app == .powerpoint, let marker {
        members.append(try stagePresentationMarker(copy, work: work, token: marker))
    }
    // Default zip add mode replaces named files even when their timestamps match.
    _ = try editorTool("/usr/bin/zip", ["-q", copy.path] + members, work: work)
    try fm.moveItem(at: copy, to: output)
}

private func transferToken(_ file: URL) throws -> String {
    let stem = file.deletingPathExtension().lastPathComponent
    guard stem.hasPrefix("Restore-"), let id = UUID(uuidString: String(stem.dropFirst(8))) else {
        throw Failure("Invalid private transfer identity")
    }
    return id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}

private func stagePresentationMarker(_ archive: URL, work: URL, token: String) throws -> String {
    guard token.utf8.count == 32, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
        throw Failure("Invalid presentation transfer marker")
    }
    let deck = try XMLDocument(data: editorTool("/usr/bin/unzip", ["-p", archive.path, "ppt/presentation.xml"]))
    let rels = try XMLDocument(data: editorTool("/usr/bin/unzip", ["-p", archive.path, "ppt/_rels/presentation.xml.rels"]))
    let relationshipNS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    guard let primary = try deck.nodes(forXPath: "/*[local-name()='presentation']/*[local-name()='sldMasterIdLst']/*[local-name()='sldMasterId'][1]").first as? XMLElement,
          let reference = primary.attribute(forLocalName: "id", uri: relationshipNS)?.stringValue else {
        throw Failure("The presentation has no primary slide master")
    }
    let links = rels.rootElement()?.children?.compactMap { $0 as? XMLElement }.filter {
        $0.attribute(forName: "Id")?.stringValue == reference && $0.attribute(forName: "Type")?.stringValue == relationshipNS + "/slideMaster"
            && $0.attribute(forName: "TargetMode")?.stringValue != "External"
    } ?? []
    guard links.count == 1, let target = links[0].attribute(forName: "Target")?.stringValue else {
        throw Failure("Cannot locate the primary slide master")
    }
    let member = target.hasPrefix("/ppt/") ? String(target.dropFirst()) : "ppt/" + target
    guard member.range(of: #"^ppt/slideMasters/[A-Za-z0-9_-]+\.xml$"#, options: .regularExpression) != nil else {
        throw Failure("Unsupported primary slide master path")
    }
    let xml = try XMLDocument(data: editorTool("/usr/bin/unzip", ["-p", archive.path, member]))
    guard let tree = try xml.nodes(forXPath: "/*[local-name()='sldMaster']/*[local-name()='cSld']/*[local-name()='spTree']").first as? XMLElement else {
        throw Failure("The slide master has no shape tree")
    }
    let ids = try tree.nodes(forXPath: ".//*[local-name()='cNvPr']/@id").compactMap { $0.stringValue.flatMap(UInt32.init) }
    let largest = ids.max() ?? 0
    guard largest < UInt32.max else { throw Failure("No available master shape ID") }
    let shape = try XMLElement(xmlString: """
        <p:sp xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
        <p:nvSpPr><p:cNvPr id="\(largest + 1)" name="OfficeResumeTransfer_\(token)" hidden="1"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
        <p:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="1" cy="1"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/></p:spPr>
        <p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>\(token)</a:t></a:r></a:p></p:txBody></p:sp>
        """)
    if let ext = tree.children?.firstIndex(where: { $0.localName == "extLst" }) { tree.insertChild(shape, at: ext) }
    else { tree.addChild(shape) }
    let out = work.appendingPathComponent(member)
    try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
    try xml.xmlData.write(to: out)
    return member
}

private func transferURL(_ item: EditorItem, host: EditorAdapter, temp: URL) -> URL {
    let ext = host.app == .word ? "docx" : host.app == .excel ? "xltx" : "potx"
    return temp.appendingPathComponent("Restore-" + item.id.uuidString).appendingPathExtension(ext)
}

private func prepareTransfer(_ file: URL, host: EditorAdapter, package: URL, temp: URL) throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: file.path) {
        if host.app == .word {
            guard fm.contentsEqual(atPath: package.path, andPath: file.path) else {
                throw Failure("The existing transfer document differs from the current recovery package")
            }
            return
        }
        // A host may have opened the transfer for editing when template creation failed.
        guard try !host.list().contains(where: { $0.path == file.path }) else {
            throw Failure("The editor still has the transfer file open")
        }
        try fm.removeItem(at: file)
    }
    if host.app == .word { try fm.copyItem(at: package, to: file) }
    else { try editorTemplate(host.app, package: package, output: file, staging: temp, marker: try transferToken(file)) }
}

private func editorTransfer(_ file: URL, host: EditorAdapter, before: Set<String>) async throws -> EditorDocument {
    try Task.checkCancellation()
    if host.app == .word {
        guard let script = Bundle.module.url(forResource: "word_resume", withExtension: "applescript") else {
            throw Failure("Missing Word template restore adapter")
        }
        let result = try editorTool("/usr/bin/osascript", [script.path, "new-from-capture", file.path])
        let name = try createdWordWindow(String(decoding: result, as: UTF8.self)).name
        // Word has verified the new document's path, body and template. Journal its
        // returned name before a separate inventory or AX read can fail.
        guard !before.contains(name) else { throw Failure("Word did not identify a new document") }
        return EditorDocument(name: name, path: "", saved: false)
    }
    try await host.open(file)
    if host.app == .excel {
        return try await host.wait { try templateWorkbook(file: file, before: before, live: $0) }
    }
    return try await host.wait { live in
        guard let name = try host.markedPresentation(file) else { return nil }
        return try createdEditorDocument(name, excluding: before, in: live)
    }
}

// Office can show its native template chooser a moment after launching with no documents.
private func dismissStartupGallery(_ process: NSRunningApplication, host: EditorAdapter,
                                   automation: EditorRecoveryAutomation) async throws {
    let arrival = await EditorWindowArrival(process: process)
    let views = try await arrival.observe({ try windows(process) }, until: { !$0.isEmpty })
    guard !process.isTerminated, views.count == 1, let gallery = views.first,
          attribute(gallery, kAXIdentifierAttribute) as? String == "DocStage",
          attribute(gallery, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
          (attribute(gallery, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { return }
    try await automation.require()
    guard try host.list().isEmpty else { return }
    try Task.checkCancellation()
    guard let button = attribute(gallery, kAXCloseButtonAttribute),
          CFGetTypeID(button) == AXUIElementGetTypeID(),
          AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    else { throw Failure("The editor's startup chooser stayed open.") }
    let final = try await arrival.observe({ try windows(process) }, until: { !$0.contains(gallery) })
    guard !final.contains(gallery) else { throw Failure("The editor's startup chooser stayed open.") }
}

/// Each attempt reconciles current host state with the item's journal before issuing any mutation.
func restoreEditorItems(_ indices: Range<Int>, restore: (Int) async throws -> Void,
                        onSkip: (Int, Error) -> Void) async throws {
    var skipped = 0
    for index in indices {
        try Task.checkCancellation()
        do {
            try await retryTransientAsync { try await restore(index) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            skipped += 1
            onSkip(index, error)
        }
    }
    try Task.checkCancellation()
    if skipped > 0 { throw RecoveryItemsSkipped(count: skipped) }
}

func cleanEditorTransfer(_ transfer: URL, wordPackage: URL?, liveSource: () throws -> EditorDocument?,
                         closeSource: (EditorDocument) throws -> Void) throws {
    let files = FileManager.default
    guard files.fileExists(atPath: transfer.path) else { return }
    func checkContents() throws {
        if let wordPackage, !files.contentsEqual(atPath: wordPackage.path, andPath: transfer.path) {
            throw Failure("The transfer document has newer saved edits")
        }
    }
    if wordPackage != nil {
        try checkContents()
        if let source = try liveSource() { try closeSource(source) }
    }
    guard try liveSource() == nil else { throw Failure("The editor still has the transfer file open") }
    try checkContents()
    try files.removeItem(at: transfer)
}

/// A missing marker can confirm an interrupted deletion only for the same proven destination.
func clearEditorMarker(owner: String, previouslyVerified: Bool, find: () throws -> String?,
                       beforeClearing: () throws -> Void, clear: () throws -> String?) throws {
    guard let found = try find() else {
        guard previouslyVerified else { throw Failure("Cannot verify the recovered presentation marker") }
        return
    }
    guard found == owner else { throw Failure("The marker belongs to a different presentation") }
    try beforeClearing()
    guard try clear() == owner else { throw Failure("Could not confirm removal of the presentation marker") }
}

func beginEditorSessionRestore(_ app: Office, from directory: URL, process captured: NSRunningApplication? = nil,
                               savedWindows: [Window] = [], capturedWithoutWindows: Bool = false,
                               metrics: RecoveryMetrics? = nil,
                               probeAutomation: ((pid_t) async -> AutomationAccess)? = nil) async throws -> HostOperation<Int> {
    var state = try EditorInventory.load(directory, app)
    let host = try EditorAdapter(app, retryInventory: false)
    let process: NSRunningApplication
    if let captured { process = captured }
    else { process = try await runningEditor(app) }
    let instance = try EditorInstance(app)
    let automation = EditorRecoveryAutomation(process: process, probe: probeAutomation)
    if capturedWithoutWindows && state.items.isEmpty {
        try await dismissStartupGallery(process, host: host, automation: automation)
    }
    let namedViews = state.items.compactMap { item -> Window? in
        guard let url = editorDocumentURL(item.path) else { return nil }
        var frame = item.frame ?? Window()
        frame.file = url
        return frame
    }
    let layoutViews = savedWindows.isEmpty ? namedViews : savedWindows + namedViews.filter { named in
        !savedWindows.contains { $0.file == named.file }
    }
    let (restoredNamed, namedInventory, placed, identity) = try await restoreNamedEditorFiles(
        host, process: process, views: namedViews, layoutViews: layoutViews, automation: automation, metrics: metrics
    )
    let temp = try officeTemporaryDirectory()
    func restoreItem(_ i: Int) async throws {
        let item = state.items[i]
        if item.path.isEmpty { try await automation.require() }
        if item.path.isEmpty && item.restored == instance {
            _ = try host.restoredView(item, instance: instance, temp: temp)
            return
        }
        guard try EditorInstance(app) == instance else { throw Failure("Editor relaunched during restore") }
        var view: AXUIElement?
        if !item.path.isEmpty {
            guard let url = editorDocumentURL(item.path), restoredNamed.contains(url) else {
                throw Failure("The editor did not open the original document.")
            }
        } else {
            let live = try host.list()
            let capture = item.captureURL(directory, host.ext)
            if instance == state.instance && !item.closed,
               let original = live.first(where: { $0.path.isEmpty && $0.name == item.name }) {
                guard let expected = item.originalWindow, host.identity(original) == expected else {
                    throw Failure("Original untitled identity is unresolved")
                }
                return
            }
            let fragment = directory.appendingPathComponent(item.id.uuidString + "-fragment." + host.ext)
            let transfer = transferURL(item, host: host, temp: temp)
            if let rebound = live.first(where: { $0.path == capture.path }) {
                guard instance == state.instance && !item.closed else { throw Failure("Capture has an unexpected live window") }
                // Preserve a full-fidelity rebound document: never close it only to restore a stale fragment.
                if host.isCaptured(capture) {
                    // A crash after closing this last full-fidelity source must still select its package.
                    state.items[i].protected = true
                    try state.write(directory, durable: true)
                    try host.act("close", rebound)
                    state.items[i].closed = true
                    try state.write(directory)
                } else {
                    throw Failure("Rebound capture is incomplete; leaving live window open")
                }
            }
            let package: URL
            if (state.items[i].protected || item.protected) && host.isCaptured(capture) {
                package = capture
            } else {
                guard host.isCaptured(fragment) else { throw Failure("Untitled capture is unavailable") }
                package = fragment
            }
            if item.restoreStarted != instance || item.newName == nil {
                var recovered: EditorDocument?
                if item.restoreStarted == instance {
                    let prior = Set(item.beforeRestore ?? [])
                    let oldNames = Set(prior.filter { $0.hasPrefix("untitled:") }.map { String($0.dropFirst(9)) })
                    if app == .excel {
                        recovered = try templateWorkbook(file: transfer, before: oldNames, live: live)
                    } else if app == .powerpoint, let name = try host.markedPresentation(transfer) {
                        recovered = try createdEditorDocument(name, excluding: oldNames, in: live)
                    }
                    guard recovered != nil else {
                        throw Failure("An interrupted restore has no confirmed destination")
                    }
                }
                let document: EditorDocument
                if let recovered {
                    document = recovered
                } else {
                    try prepareTransfer(transfer, host: host, package: package, temp: temp)
                    if app == .word {
                        if try !host.list().contains(where: { $0.path == transfer.path }) {
                            try await host.open(transfer)
                        }
                        _ = try await host.exact(transfer)
                    }
                    let before = try host.list().filter { $0.path != transfer.path }
                    var started = state
                    started.items[i].restoreStarted = instance
                    started.items[i].beforeRestore = before.map(\.key)
                    started.items[i].newName = nil
                    started.items[i].newWindow = nil
                    started.items[i].clearingMarker = nil
                    try started.write(directory, durable: true)
                    state = started
                    document = try await editorTransfer(transfer, host: host, before: Set(before.filter { $0.path.isEmpty }.map(\.name)))
                }
                state.items[i].newName = document.name
                state.items[i].newWindow = host.identity(document)
                try state.write(directory, durable: true)
                // Office's native document can precede its accessibility window.
                if state.items[i].newWindow == nil, app != .excel || host.window(document) == nil {
                    let arrival = await EditorWindowArrival(process: process)
                    if let anchor = try await arrival.observe({ host.identity(document) }, until: { $0 != nil }) {
                        state.items[i].newWindow = anchor
                        try state.write(directory)
                    }
                }
            }
            guard let name = state.items[i].newName else { throw Failure("Missing restored document name") }
            let confirmedView = try host.restoredView(state.items[i], instance: instance, temp: temp)
            view = confirmedView
            try? host.restoreAdditionalViews(state.items[i], name: name, anchor: confirmedView)
            if app == .powerpoint {
                var owner = name
                if let path = editorWindowURL(confirmedView) {
                    let matches = try host.list().filter { editorDocumentURL($0.path) == path }
                    guard matches.count == 1 else { throw Failure("Cannot identify the recovered presentation") }
                    owner = matches[0].name
                }
                // Only an exact, journaled window can witness a prior deletion on a repeat.
                let previouslyVerified = try item.clearingMarker == instance && host.view(item.newWindow).map { CFEqual($0, confirmedView) } == true
                try clearEditorMarker(owner: owner, previouslyVerified: previouslyVerified,
                                      find: { try host.markedPresentation(transfer) }, beforeClearing: {
                    if state.items[i].clearingMarker != instance {
                        var clearing = state
                        clearing.items[i].clearingMarker = instance
                        try clearing.write(directory, durable: true)
                        state = clearing
                    }
                }, clear: { try host.markedPresentation(transfer, clearFrom: owner) })
            }
            try cleanEditorTransfer(transfer, wordPackage: app == .word ? package : nil, liveSource: {
                try host.list().first { $0.path == transfer.path }
            }, closeSource: { try host.act("close-seed", $0) })
        }
        if (item.untitledViewCount ?? 1) == 1, let frame = item.frame, let view, !exactFrameMatches(frame, record(view)) {
            try? place(view, frame)
        }
        if item.restored != instance {
            var completed = state
            completed.items[i].restored = instance
            try completed.write(directory)
            state = completed
        }
    }
    let skipped: Int
    do {
        try await finishEditorJournal(flush: { try state.write(directory, durable: true) }) {
            try await restoreEditorItems(state.items.indices, restore: restoreItem) { index, error in
                print("\(app): skipped restoring \(state.items[index].name) (\(error.localizedDescription))")
            }
        }
        skipped = 0
    } catch let partial as RecoveryItemsSkipped { skipped = partial.count }

    let savedPaths = Set(savedWindows.compactMap { $0.file.map(namedLayoutURL) })
    let layout = savedWindows + namedViews.filter { view in
        view.file.map { restoredNamed.contains($0) && !savedPaths.contains(namedLayoutURL($0)) } == true
    }
    // Untitled recovery can rebuild Office windows after the named-file confirmation.
    let inventory = namedViews.isEmpty || state.items.contains { $0.path.isEmpty } ? nil : namedInventory
    let pendingLayout = inventory == nil ? layout : pendingNamedLayout(layout, placed: placed)
    if pendingLayout.count < layout.count { metrics?.addWindows(WindowRestoreCounts(placed: layout.count - pendingLayout.count)) }
    return try await beginNamedWindowLayout(app: app, savedWindows: pendingLayout, process: process, inventory: inventory,
                                            identity: inventory == nil ? nil : identity, metrics: metrics) { skipped }
}

// Successful items can precede a skipped item or cancellation. Flush their receipts on either exit,
// preserving both skipped-item counts and journal write failures without masking CancellationError.
func finishEditorJournal(flush: () throws -> Void, operation: () async throws -> Void) async throws {
    do {
        try await operation()
    } catch is CancellationError {
        try? flush()
        throw CancellationError()
    } catch {
        do {
            try flush()
        } catch let flushError {
            throw Failure("\(error.localizedDescription) (journal write failed: \(flushError.localizedDescription))")
        }
        throw error
    }
    try flush()
}
