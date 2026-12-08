import AppKit
import XCTest
@testable import OfficeResume

final class EditorSessionTests: XCTestCase {
    func testWordTransferCleanupRechecksBytesAndConfirmsClosure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let package = dir.appendingPathComponent("capture.docx")
        let transfer = dir.appendingPathComponent("transfer.docx")
        let capture = Data("captured".utf8), edited = Data("later edits".utf8)
        try capture.write(to: package)
        try edited.write(to: transfer)
        XCTAssertThrowsError(try cleanEditorTransfer(transfer, wordPackage: package, liveSource: { nil }, closeSource: { _ in
            XCTFail("Attempted to close a changed transfer")
        }))
        XCTAssertEqual(try Data(contentsOf: transfer), edited)

        let document = EditorDocument(name: "transfer", path: transfer.path, saved: true)
        var open: EditorDocument? = document
        try capture.write(to: transfer)
        // A host can finish writing while it closes the transfer.
        XCTAssertThrowsError(try cleanEditorTransfer(transfer, wordPackage: package, liveSource: { open }, closeSource: { _ in
            try edited.write(to: transfer)
            open = nil
        }))
        XCTAssertEqual(try Data(contentsOf: transfer), edited)
        try capture.write(to: transfer)
        open = document
        XCTAssertThrowsError(try cleanEditorTransfer(transfer, wordPackage: package, liveSource: { open }, closeSource: { _ in }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: transfer.path))
        XCTAssertThrowsError(try cleanEditorTransfer(transfer, wordPackage: package, liveSource: { throw Failure("Unreadable inventory") }, closeSource: { _ in }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: transfer.path))
        try cleanEditorTransfer(transfer, wordPackage: package, liveSource: { open }, closeSource: { _ in open = nil })
        XCTAssertFalse(FileManager.default.fileExists(atPath: transfer.path))
        XCTAssertEqual(try Data(contentsOf: package), capture)
    }

    func testWordCreationRequiresTheDocumentNameAndWindowCaption() throws {
        XCTAssertThrowsError(try createdWordWindow("closed\n"))
        XCTAssertThrowsError(try createdWordWindow("Document1\n"))
        let result = try createdWordWindow("Document1\nDocument1 — Word\n")
        XCTAssertEqual(result.name, "Document1")
        XCTAssertEqual(result.caption, "Document1 — Word")
    }

    func testMarkerCleanupRequiresMatchingOwnerAndVerifiedRemoval() throws {
        let name = "Presentation 1"
        var intents = 0, deletions = 0
        func verify(found: String?, result: String?, prior: Bool = false) throws {
            try clearEditorMarker(owner: name, previouslyVerified: prior, find: { found },
                                  beforeClearing: { intents += 1 },
                                  clear: { deletions += 1; return result })
        }
        XCTAssertThrowsError(try verify(found: nil, result: nil))
        XCTAssertThrowsError(try verify(found: "Other presentation", result: name))
        XCTAssertEqual(intents, 0)
        XCTAssertEqual(deletions, 0)
        XCTAssertThrowsError(try verify(found: name, result: nil))
        XCTAssertEqual(intents, 1)
        try verify(found: nil, result: nil, prior: true)
        XCTAssertEqual(deletions, 1, "A verified prior deletion must not be repeated")
        try verify(found: name, result: name)
        XCTAssertEqual(deletions, 2)
    }

    func testEditorRestoreExhaustsOnlyTheFailedItemAndContinuesLaterItems() async throws {
        var attempts = [0, 0, 0, 0], skipped: [Int] = [], completed: [Int] = []
        var existing: [EditorDocument] = [], opens = 0
        do {
            try await restoreEditorItems(attempts.indices) { index in
                attempts[index] += 1
                if index == 0 { throw Failure("Host busy") }
                if index == 1 { throw Failure("Original is unavailable") }
                if index == 2 {
                    _ = try await namedEditorDocument("/fixture", live: existing) { path in
                        // The host opened the file but acknowledgement failed.
                        opens += 1
                        existing = [EditorDocument(name: "fixture", path: path, saved: true)]
                        throw Failure("Inventory changed")
                    }
                }
                completed.append(index)
            } onSkip: { index, _ in skipped.append(index) }
            XCTFail("Skipped items must not publish a success receipt")
        } catch let error as RecoveryItemsSkipped {
            XCTAssertEqual(error.count, 2)
        }
        XCTAssertEqual(attempts, [2, 1, 2, 1])
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(skipped, [0, 1])
        XCTAssertEqual(completed, [2, 3])
    }

    private func liveEdit(_ app: Office, file: URL, value: Int) throws {
        let kind: String, edit: String
        switch app {
        case .word:
            kind = "document"
            edit = "set content of text object of f to \"\(value)\"\nset bold of font object of text object of f to true"
        case .excel:
            kind = "workbook"
            edit = "set value of range \"A1\" of worksheet 1 of f to \(value)"
        case .powerpoint:
            kind = "presentation"
            edit = "set content of text range of text frame of shape 1 of slide 1 of f to \"\(value)\""
        case .outlook: throw Failure("Expected a fixture editor")
        }
        let script = """
        on run argv
            set expectedFile to (POSIX file (item 1 of argv)) as alias
            tell application id "\(app.rawValue)"
                set f to \(kind) (item 2 of argv)
                if path of f as text is "" then error "Expected the known file"
                set nativeName to full name of f as text
                if nativeName starts with "/" then
                    if nativeName is not (item 1 of argv) then error "Different file"
                else if (nativeName as alias) is not expectedFile then
                    error "Different file"
                end if
                \(edit)
                if saved of f then error "Fixture did not retain an unsaved edit"
            end tell
        end run
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script, file.path, file.lastPathComponent]
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure("Fixture edit failed") }
    }

    /// The fixture driver creates three marked documents and validates their content and
    /// first-save dialogs outside XCTest. Ordinary unit runs never touch live Office.
    func testNativeSession() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixture = env["OFFICE_RESUME_EDITOR_FIXTURE"], let id = env["OFFICE_RESUME_EDITOR_APP"],
              let app = Office(rawValue: id) else { throw XCTSkip("Run Tests/native_editor_session.py for native editor acceptance") }
        let dir = URL(fileURLWithPath: fixture, isDirectory: true)
        let state = dir.appendingPathComponent("state")
        guard dir.path.hasPrefix(try officeTemporaryDirectory().path + "/"),
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("fixtures-ready").path),
              let process = app.running else { throw Failure("Expected a running fixture host and isolated profile directory") }
        // Seed a failed earlier private destination. Named saves must still finish;
        // the untitled source stays open, and the host captures its editable fallback.
        let untitledName = try String(contentsOf: dir.appendingPathComponent("fixtures-ready"), encoding: .utf8)
        guard !untitledName.isEmpty, let launch = process.launchDate else { throw Failure("Incomplete test fixture") }
        let itemID = UUID()
        let ext = app == .word ? "docx" : app == .excel ? "xlsx" : "pptx"
        let privateFile = state.appendingPathComponent(itemID.uuidString + "." + ext)
        let initial: [String: Any] = [
            "version": 1, "app": app.rawValue,
            "instance": ["pid": process.processIdentifier, "launch": launch.timeIntervalSinceReferenceDate] as [String: Any],
            "items": [["id": itemID.uuidString, "name": untitledName, "path": "", "protected": false, "closed": false] as [String: Any]]
        ]
        let inventory = state.appendingPathComponent("editor.json")
        try JSONSerialization.data(withJSONObject: initial).write(to: inventory, options: .atomic)
        let marker = Data("Fixture preexisting destination".utf8)
        try marker.write(to: privateFile, options: .withoutOverwriting)
        do {
            try await prepareEditorSession(app, in: state)
            XCTFail("Expected an unprotected source to remain open")
        } catch { XCTAssertTrue(error.localizedDescription.contains("still open")) }
        let written = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: inventory)) as? [String: Any])
        let items = try XCTUnwrap(written["items"] as? [[String: Any]])
        XCTAssertEqual(items.filter { ($0["path"] as? String)?.isEmpty == false && $0["protected"] as? Bool == true }.count, 2)
        XCTAssertEqual(try Data(contentsOf: privateFile), marker)
        let fallback = state.appendingPathComponent(itemID.uuidString + "-fragment." + ext)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fallback.path), "Untitled editable fallback was not produced")
        try FileManager.default.removeItem(at: privateFile)
        try await prepareEditorSession(app, in: state)
        try await prepareEditorSession(app, in: state)
        let originals = items.compactMap { ($0["path"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } }
        let edited = try XCTUnwrap(originals.first { $0.lastPathComponent.hasSuffix("-edited." + ext) })
        let clean = try XCTUnwrap(originals.first { $0.lastPathComponent.hasSuffix("-clean." + ext) })
        try liveEdit(app, file: privateFile, value: 23)
        try liveEdit(app, file: edited, value: 23)
        try await closeEditorDocuments(app, in: state)
        XCTAssertTrue(process.terminate())
        for _ in 0..<100 where !process.isTerminated { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(process.isTerminated)
        // Simulate an external update while the host is closed.
        try Data(contentsOf: edited).write(to: clean, options: .atomic)
        let firstRestore = try await beginEditorSessionRestore(app, from: state)
        guard case .finished(0) = firstRestore else { return XCTFail("The fixture restore did not complete") }
        try liveEdit(app, file: edited, value: 42)
        let repeatRestore = try await beginEditorSessionRestore(app, from: state)
        guard case .finished(0) = repeatRestore else { return XCTFail("The repeat fixture restore did not complete") }
    }

    func testFallbackPackagesPreserveEditableContent() throws {
        let supplied = ProcessInfo.processInfo.environment["OFFICE_RESUME_FRAGMENT_TEST_OUTPUT"]
        let temp = try supplied.map { URL(fileURLWithPath: $0) } ??
            officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { if supplied == nil { try? FileManager.default.removeItem(at: temp) } }
        let seeds = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/OfficeResume/Resources/EditorSeeds")
        let workbook: [[String: Any]] = [
            ["sheetName": "First & <1>", "firstRow": 5, "firstColumn": 26,
             "cellRows": [[["cellNumber": 2.5], ["cellText": "=SUM(A1:A3)"]], [],
                          [["cellNumber": 5, "cellFormula": "=Z5*2"], ["cellFlag": true]]]],
            ["sheetName": "Other", "firstRow": 1, "firstColumn": 1,
             "cellRows": [[["cellText": "  00042  "], ["cellNumber": 5, "cellFormula": "='First & <1>'!Z7"]]]],
            ["sheetName": "Empty", "firstRow": 1, "firstColumn": 1, "cellRows": []]
        ]
        let slides = [["Heading & title", "Line <1>\rLine 2"], [], ["Last 📄", ""]]
        func write(_ app: Office, _ ext: String, _ payload: Any) throws -> URL {
            let out = temp.appendingPathComponent("fragment." + ext)
            try editorFragmentPackage(app, payload: JSONSerialization.data(withJSONObject: payload),
                                      seed: seeds.appendingPathComponent("blank." + ext), output: out)
            return out
        }
        func part(_ archive: URL, _ member: String) throws -> XMLDocument {
            try XMLDocument(data: editorTool("/usr/bin/unzip", ["-p", archive.path, member]))
        }
        let doc = try write(.word, "docx", [["A & B", "<a> 📄"], ["second line"]])
        XCTAssertTrue(try part(doc, "word/document.xml").rootElement()?.stringValue?.contains("<a> 📄") == true)
        let book = try write(.excel, "xlsx", workbook)
        let sheet = try part(book, "xl/worksheets/sheet1.xml")
        XCTAssertEqual(try sheet.nodes(forXPath: "//*[@r='Z7']/*[local-name()='f']").first?.stringValue, "Z5*2")
        XCTAssertEqual(try sheet.nodes(forXPath: "//*[@r='AA5']/@t").first?.stringValue, "inlineStr")
        XCTAssertEqual(try part(book, "xl/workbook.xml").nodes(forXPath: "//*[local-name()='sheet']/@name").compactMap(\.stringValue), ["First & <1>", "Other", "Empty"])
        let deck = try write(.powerpoint, "pptx", slides)
        for (offset, texts) in slides.enumerated() {
            let slide = try part(deck, "ppt/slides/slide\(offset + 1).xml")
            XCTAssertEqual(try slide.nodes(forXPath: "//*[local-name()='sp']").count, texts.count)
        }
    }

    func testTemplateArchiveKeepsOriginalAndUsesTemplateContentType() throws {
        let temp = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/OfficeResume/Resources/EditorSeeds")
        for (app, ext) in [(Office.excel, "xlsx"), (.powerpoint, "pptx")] {
            let original = root.appendingPathComponent("blank." + ext)
            let before = try Data(contentsOf: original)
            let output = temp.appendingPathComponent(ext + ".zip")
            let marker = "0123456789abcdef0123456789abcdef"
            try editorTemplate(app, package: original, output: output, staging: temp, marker: app == .powerpoint ? marker : nil)
            if app == .powerpoint {
                let member = "ppt/slideMasters/slideMaster1.xml"
                let master = try XMLDocument(data: editorTool("/usr/bin/unzip", ["-p", output.path, member]))
                let query = "//*[local-name()='cNvPr'][@name='OfficeResumeTransfer_" + marker + "']"
                XCTAssertEqual(try master.nodes(forXPath: query).count, 1)
                let deck = "ppt/presentation.xml"
                XCTAssertEqual(try editorTool("/usr/bin/unzip", ["-p", original.path, deck]),
                               try editorTool("/usr/bin/unzip", ["-p", output.path, deck]))
            }
            XCTAssertEqual(try Data(contentsOf: original), before)
            let task = Process(), result = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            task.arguments = ["-p", output.path, "\\[Content_Types\\].xml"]
            task.standardOutput = result
            try task.run()
            let xml = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            task.waitUntilExit()
            XCTAssertEqual(task.terminationStatus, 0)
            XCTAssertTrue(xml.contains(".template.main+xml"))
        }
    }

    func testVerifiedCaptureCacheInvalidatesOnSizeOrTimestampChange() {
        let cache = VerifiedCaptureCache()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = t1.addingTimeInterval(1)
        cache.record("/tmp/sample.docx", size: 1234, modified: t1)
        XCTAssertTrue(cache.contains("/tmp/sample.docx", size: 1234, modified: t1))
        XCTAssertFalse(cache.contains("/tmp/sample.docx", size: 1235, modified: t1))
        XCTAssertFalse(cache.contains("/tmp/sample.docx", size: 1234, modified: t2))
        XCTAssertFalse(cache.contains("/tmp/other.docx", size: 1234, modified: t1))
    }
}
