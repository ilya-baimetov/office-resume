import AppKit
import ApplicationServices
import CryptoKit

private func jsonSafeFontDictionary(_ raw: [String: Any]) -> [String: Any] {
    var clean: [String: Any] = [:]
    for (key, value) in raw {
        switch value {
        case let string as String:
            clean[key] = string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                clean[key] = number.boolValue
            } else if number.doubleValue.isFinite {
                clean[key] = number
            }
        default:
            continue
        }
    }
    return clean
}

// Ignore spell-check and selection attributes, which may change without an edit.
func outlookFontFingerprint(_ text: NSAttributedString) -> String? {
    var runs: [[String: Any]] = []
    text.enumerateAttribute(NSAttributedString.Key("AXFont"), in: NSRange(location: 0, length: text.length)) {
        font, range, _ in
        if let font = font as? [String: Any] {
            let safe = jsonSafeFontDictionary(font)
            if !safe.isEmpty {
                runs.append(["offset": range.location, "length": range.length, "font": safe])
            }
        }
    }
    guard !runs.isEmpty, JSONSerialization.isValidJSONObject(runs),
          let data = try? JSONSerialization.data(withJSONObject: runs, options: .sortedKeys)
    else { return nil }
    return Data(SHA256.hash(data: data)).base64EncodedString()
}

private func composeFontFingerprint(_ body: AXUIElement, text: String) -> String? {
    var range = CFRange(location: 0, length: text.utf16.count)
    guard range.length > 0, let nativeRange = AXValueCreate(.cfRange, &range) else { return nil }
    var result: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(body, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                     nativeRange, &result) == .success,
          let rich = result as? NSAttributedString else { return nil }
    return outlookFontFingerprint(rich)
}

private func axParent(_ element: AXUIElement) -> AXUIElement? {
    guard let value = attribute(element, kAXParentAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

private func axAncestors(_ element: AXUIElement) -> [AXUIElement] {
    var chain: [AXUIElement] = []
    var current: AXUIElement? = element
    var seen = Set<AXUIElement>()
    while let node = current, seen.insert(node).inserted, chain.count < 64 {
        chain.append(node)
        current = axParent(node)
    }
    return chain
}

private func isReadingPane(_ element: AXUIElement, role: String?) -> Bool {
    guard role == "AXWebArea" else { return false }
    return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
        attribute(element, $0) as? String == "Reading Pane"
    }
}

enum OutlookAttachmentScope<Node> {
    case empty, unknown, grid(Node)
}

// Axes can include a message preview and inline editor in a single window. A
// sibling grid does not establish which message owns the attachments.
func outlookAttachmentScope<Node: Hashable>(subject: [Node], body: [Node], grids: [[Node]],
                                             window: Node, hasMailbox: Bool) -> OutlookAttachmentScope<Node> {
    guard !grids.isEmpty else { return .empty }
    guard let root = subject.first(where: Set(body).contains), root != window || !hasMailbox else { return .unknown }
    let scoped = grids.filter { $0.contains(root) }
    guard scoped.count == 1, let grid = scoped[0].first else { return .unknown }
    return .grid(grid)
}

struct OutlookComposeObservation {
    let subject: String?
    var fields: [String: String]?
    let saved: Bool
}

// Walk the editor once when a check needs both its content and save receipt.
func observeOutlookCompose(in window: AXUIElement, includeSaveStatus: Bool) -> OutlookComposeObservation? {
    var pending = [(window, false)]
    var visited = Set<AXUIElement>()
    var subjects: [AXUIElement] = [], bodies: [AXUIElement] = []
    var attachmentGrids: [AXUIElement] = []
    var hasMailbox = false
    var hasRecipientField = false
    var fields: [String: String] = [:]
    var saving = false
    var saved = false
    while let (element, inWebArea) = pending.popLast() {
        guard visited.insert(element).inserted else { continue }
        guard visited.count <= 2048 else { return nil }
        let role = attribute(element, kAXRoleAttribute) as? String
        // Skip the read-only Reading Pane so received email threads and their attachments
        // cannot consume the node budget or be mistaken for inline compose attachments.
        if isReadingPane(element, role: role) { hasMailbox = true; continue }
        if role == kAXOutlineRole { hasMailbox = true }
        if includeSaveStatus {
            if role == kAXProgressIndicatorRole { saving = true }
            if role == kAXStaticTextRole, !inWebArea {
                let labels = [kAXDescriptionAttribute, kAXValueAttribute].compactMap { attribute(element, $0) as? String }
                saving = saving || labels.contains {
                    $0.hasPrefix("Uploading") || $0.hasPrefix("Saving draft") || $0.hasPrefix("Draft saving")
                }
                saved = saved || labels.contains { $0.hasPrefix("Draft saved") }
            }
        }
        let identifier = attribute(element, kAXIdentifierAttribute) as? String
        if identifier == "attachmentGrid" { attachmentGrids.append(element) }
        if identifier == "accountPicker" { fields["from"] = attribute(element, kAXValueAttribute) as? String }
        if let identifier, ["toTextField", "ccTextField", "bccTextField"].contains(identifier) {
            let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            fields[identifier] = ([attribute(element, kAXValueAttribute) as? String ?? ""] +
                children.compactMap { attribute($0, kAXValueAttribute) as? String }).joined(separator: "\n")
        }
        if role == kAXTextFieldRole {
            if identifier == "subjectTextField" { subjects.append(element) }
            if identifier == "toTextField" { hasRecipientField = true }
        }
        if inWebArea && role == kAXTextAreaRole {
            var editable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &editable) == .success,
               editable.boolValue { bodies.append(element) }
            continue
        }
        if role == kAXOutlineRole || role == kAXTableRole { continue }
        let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        for child in children.reversed() { pending.append((child, inWebArea || role == "AXWebArea")) }
    }
    let subject: String?
    if subjects.count == 1 { subject = attribute(subjects[0], kAXValueAttribute) as? String }
    else { subject = nil }
    var observation = OutlookComposeObservation(subject: subject, fields: nil, saved: saved && !saving)
    guard hasRecipientField, let subject, bodies.count == 1,
          let body = attribute(bodies[0], kAXValueAttribute) as? String else { return observation }
    fields["subject"] = subject
    fields["bodyText"] = body
    fields["fontFingerprint"] = composeFontFingerprint(bodies[0], text: body)
    switch outlookAttachmentScope(subject: axAncestors(subjects[0]), body: axAncestors(bodies[0]),
                                  grids: attachmentGrids.map(axAncestors), window: window, hasMailbox: hasMailbox) {
    case .empty:
        fields["attachmentNames"] = "[]"
    case .unknown:
        fields["attachmentOwnership"] = "unknown"
    case .grid(let grid):
        var children = [grid], seen = Set<AXUIElement>(), names: [String] = []
        while let child = children.popLast() {
            guard seen.insert(child).inserted else { continue }
            guard seen.count <= 2048 else { return nil }
            if attribute(child, kAXDescriptionAttribute) as? String == "Attachment name" {
                guard let name = attribute(child, kAXValueAttribute) as? String, !name.isEmpty else { return nil }
                names.append(name)
            }
            children += attribute(child, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        guard let data = try? JSONEncoder().encode(names.sorted()) else { return nil }
        fields["attachmentNames"] = String(decoding: data, as: UTF8.self)
    }
    observation.fields = fields
    return observation
}

func composeText(in window: AXUIElement) -> [String: String]? {
    observeOutlookCompose(in: window, includeSaveStatus: false)?.fields
}

struct OutlookWindowKey: Hashable {
    let title: String
    let x, y, width, height: Double

    init?(_ entry: [String: Any]) {
        guard let title = entry["title"] as? String, let bounds = entry["bounds"] as? [String: Double],
              let x = bounds["x"], let y = bounds["y"], let width = bounds["width"], let height = bounds["height"],
              width > 0, height > 0 else { return nil }
        self.title = title
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init?(_ window: AXUIElement) {
        let attrs = readWindowAttributes(window)
        guard let title = attrs.title, let point = attrs.position, let size = attrs.size,
              size.width > 0, size.height > 0 else { return nil }
        self.title = title
        (x, y, width, height) = (point.x, point.y, size.width, size.height)
    }
}

func captureOutlookDraftText(_ entries: [[String: Any]], process: NSRunningApplication?,
                             preRead: [(view: AXUIElement, key: OutlookWindowKey?)]? = nil,
                             onSaveStatus: ((AXUIElement, Bool) -> Void)? = nil) -> [[String: Any]] {
    guard entries.contains(where: { $0["kind"] as? String == "unresolved" }),
          let process, !process.isTerminated, AXIsProcessTrusted() else { return entries }
    func fields(_ view: AXUIElement) -> [String: String]? {
        let observation = observeOutlookCompose(in: view, includeSaveStatus: onSaveStatus != nil)
        onSaveStatus?(view, observation?.saved == true)
        return observation?.fields
    }
    if let preRead {
        return enrichOutlookDrafts(entries, views: preRead, windowKey: { $0.key },
                                   confirmKey: { OutlookWindowKey($0.view) }, fields: { fields($0.view) })
    }
    guard let live = try? windows(process) else { return entries }
    return enrichOutlookDrafts(entries, views: live, windowKey: OutlookWindowKey.init, fields: fields)
}

func enrichOutlookDrafts<View>(_ entries: [OutlookEntry], views: [View], windowKey: (View) -> OutlookWindowKey?,
                               confirmKey: ((View) -> OutlookWindowKey?)? = nil,
                               fields: (View) -> [String: String]?) -> [OutlookEntry] {
    let keyedEntries = entries.map(OutlookWindowKey.init)
    let counts = keyedEntries.compactMap { $0 }.reduce(into: [OutlookWindowKey: Int]()) { $0[$1, default: 0] += 1 }
    let keyedViews = views.compactMap { view in windowKey(view).map { ($0, view) } }
    let viewsByKey = Dictionary(grouping: keyedViews, by: { $0.0 })
    return zip(entries, keyedEntries).map { entry, key in
        guard entry["kind"] as? String == "unresolved", let key, counts[key] == 1,
              let matches = viewsByKey[key], matches.count == 1 else { return entry }
        let view = matches[0].1
        guard let fields = fields(view) else { return entry }
        let confirmed = confirmKey != nil ? confirmKey!(view) : windowKey(view)
        guard confirmed == key else { return entry }
        var result = entry
        result["kind"] = "draftText"
        result.merge(fields) { _, value in value }
        result["reason"] = "Draft text captured. Outlook did not expose the mailbox item to reopen."
        return result
    }
}

// Export the saved text beside the checkpoint even if Outlook automation is unavailable.
func recoverOutlookDraftText(from checkpoint: URL) throws -> [URL] {
    try checkpointEntries(Data(contentsOf: checkpoint)).enumerated().compactMap { index, entry in
        guard entry["kind"] as? String == "draftText" else { return nil }
        return try recoverOutlookDraftText(entry, index: index, from: checkpoint)
    }
}

func recoverOutlookDraftText(_ entry: OutlookEntry, index: Int, from checkpoint: URL,
                             preserveVersions: Bool = false) throws -> URL {
    guard let subject = entry["subject"] as? String, let body = entry["bodyText"] as? String else {
        throw Failure("Incomplete draft text at window " + String(index + 1))
    }
    let directory = checkpoint.appendingPathExtension("recovered")
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    } catch let error as CocoaError where error.code == .fileWriteFileExists {
        // An earlier restore may have exported text beside the same checkpoint.
    }
    let attrs = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard attrs.isDirectory == true, attrs.isSymbolicLink != true else {
        throw Failure("Expected a local draft recovery directory")
    }
    let data = Data(("Subject: " + subject + "\n\n" + body).utf8)
    // Monitored restore may reuse the same checkpoint path for later drafts.
    let version = preserveVersions ? "-" + SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined() : ""
    let file = directory.appendingPathComponent("Draft-\(index + 1)\(version).txt")
    do { try data.write(to: file, options: .withoutOverwriting) }
    catch let error as CocoaError where error.code == .fileWriteFileExists {
        let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              try Data(contentsOf: file) == data else {
            throw Failure("Existing draft recovery file differs. Preserved it at " + file.path +
                          ". Captured text remains in " + checkpoint.path)
        }
    }
    return file
}
