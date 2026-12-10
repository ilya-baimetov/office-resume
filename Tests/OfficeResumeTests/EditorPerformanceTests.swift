import AppKit
import ApplicationServices
import XCTest
@testable import OfficeResume

final class EditorPerformanceTests: XCTestCase {
    private var resources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/OfficeResume/Resources")
    }

    func testWorkerAcknowledgesFramedRequestsAndContinuesAfterCommandError() throws {
        let script = try String(contentsOf: resources.appendingPathComponent("editor.applescript"), encoding: .utf8)
        let protocolStart = try XCTUnwrap(script.range(of: "on encodeRows("))
        let listStart = try XCTUnwrap(script.range(of: "on listDocuments("))
        let readStart = try XCTUnwrap(script.range(of: "on readBytes("))
        let encode = String(script[protocolStart.lowerBound..<listStart.lowerBound])
        let framing = String(script[readStart.lowerBound...])
        let session = try EditorScriptSession(source: """
            use framework "Foundation"
            on performCommand(args)
                if (item 1 of args) is "fail" then error "Fixture failure"
                return item 1 of args
            end performCommand
            """ + "\n" + encode + framing)
        let large = String(repeating: "office 📄 \"\n", count: 12_000)
        XCTAssertEqual(try session.run([large]), Data(large.utf8))
        XCTAssertThrowsError(try session.run(["fail"]))
        XCTAssertEqual(try session.run(["next"]), Data("next".utf8))
    }

    /// Uses exact paths and never closes the host or any unrelated document.
    func testNativeWordLocalRestoreWithBlockedAutomation() async throws {
        guard ProcessInfo.processInfo.environment["OFFICE_RESUME_TEST_LOCAL_WORD_RESTORE"] == "1" else {
            throw XCTSkip("Opt-in native Word restore test")
        }
        guard AXIsProcessTrusted(), let word = Office.word.running, let launch = word.launchDate else {
            throw XCTSkip("An existing Word process and Accessibility access are required.")
        }
        let root = try officeTemporaryDirectory().appendingPathComponent("word-local-restore-" + UUID().uuidString)
        let sessions = root.appendingPathComponent("Sessions")
        let paths = Set((1...2).map { root.appendingPathComponent(root.lastPathComponent + "-\($0).docx") })
        let plan = PlannedHost(generation: UUID(), launch: launch, pid: word.processIdentifier, windows: paths.map { Window(file: $0) })
        let state = plan.directory(.word, in: sessions)
        let fm = FileManager.default
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
        func inventory() throws -> [(AXUIElement, URL)] {
            try windows(word).compactMap { window in
                guard let file = editorWindowURL(window), paths.contains(file) else { return nil }
                return (window, file)
            }
        }
        func closeFixtures() throws {
            for (window, _) in try inventory() {
                guard let button = attribute(window, kAXCloseButtonAttribute),
                      CFGetTypeID(button) == AXUIElementGetTypeID(),
                      AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success else {
                    throw Failure("Could not close a disposable Word window.")
                }
            }
        }
        defer {
            try? closeFixtures()
            try? fm.removeItem(at: root)
        }
        for path in paths {
            try fm.copyItem(at: resources.appendingPathComponent("EditorSeeds/blank.docx"), to: path)
        }
        let namedItems: [[String: Any]] = paths.map {
            ["id": UUID().uuidString, "name": $0.lastPathComponent, "path": $0.path,
             "protected": true, "closed": true]
        }
        let untitledItems: [[String: Any]] = (1...2).map {
            ["id": UUID().uuidString, "name": "Disposable Untitled \($0)", "path": "",
             "protected": false, "closed": true]
        }
        func writeInventory(_ items: [[String: Any]]) throws {
            let checkpoint: [String: Any] = [
                "version": 1, "app": Office.word.rawValue,
                "instance": ["pid": word.processIdentifier, "launch": launch.timeIntervalSinceReferenceDate] as [String: Any],
                "items": items,
            ]
            try JSONSerialization.data(withJSONObject: checkpoint).write(to: state.appendingPathComponent("editor.json"))
        }
        func checkWindows() throws {
            let observed = try inventory().map { $0.1 }
            XCTAssertEqual(Set(observed), paths)
            XCTAssertEqual(observed.count, paths.count)
        }
        try writeInventory(namedItems)
        try PlannedSession(version: 1, hosts: [Office.word.rawValue: plan]).write(sessions)
        _ = try await resumePlannedOffice(root: sessions)
        try checkWindows()
        XCTAssertNotNil(try PlannedSession.read(sessions)?.hosts[Office.word.rawValue]?.resumedLaunch)

        try closeFixtures()
        let arrival = await EditorWindowArrival(process: word)
        let remaining = try await arrival.observe({ try inventory().count }, until: { $0 == 0 })
        XCTAssertEqual(remaining, 0)
        try writeInventory(namedItems + untitledItems)
        var checks = 0
        let restore = try await beginEditorSessionRestore(.word, from: state, process: word, probeAutomation: { _ in
            checks += 1
            return .unavailable("Automation permission check timed out.")
        })
        guard case .finished(2) = restore else { return XCTFail("Only the untitled items should be skipped.") }
        XCTAssertEqual(checks, 1)
        try checkWindows()
        try writeInventory(namedItems)
        let repeatRestore = try await beginEditorSessionRestore(.word, from: state, process: word, probeAutomation: { _ in
            XCTFail("Saved local documents must not need an Automation permission check.")
            return .denied
        })
        guard case .finished(0) = repeatRestore else { return XCTFail("Named-only repeat should fully restore.") }
        try checkWindows()
        try closeFixtures()
        let closed = try await arrival.observe({ try inventory().count }, until: { $0 == 0 })
        XCTAssertEqual(closed, 0)
    }

    /// Run explicitly with an empty Word session. Use only paths from our unique directory.
    func testNamedWordScale() async throws {
        guard ProcessInfo.processInfo.environment["OFFICE_RESUME_TEST_WORD_SCALE"] == "1" else {
            throw XCTSkip("Opt-in live Word performance test")
        }
        let fm = FileManager.default
        let base = try officeTemporaryDirectory().appendingPathComponent("word-scale-" + UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        let word = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: Office.word.rawValue))
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        func paths() throws -> Set<String> {
            guard Office.word.running != nil else { return [] }
            let source = """
                use framework "Foundation"
                tell application id "com.microsoft.Word"
                    set resultPaths to {}
                    repeat with docIndex from 1 to count documents
                        set d to document docIndex
                        if path of d is "" then error "Unexpected untitled document"
                        set f to full name of d as text
                        if f does not start with "/" then set f to POSIX path of (f as alias)
                        set end of resultPaths to f
                    end repeat
                end tell
                set payload to current application's NSJSONSerialization's dataWithJSONObject:resultPaths options:0 |error|:(missing value)
                return (current application's NSString's alloc()'s initWithData:payload encoding:4) as text
                """
            return try Set(JSONDecoder().decode([String].self, from: editorTool("/usr/bin/osascript", ["-e", source])))
        }
        func check(_ expected: Set<String>) throws {
            guard try paths() == expected else { throw Failure("Word's open documents differ from the performance fixture") }
        }
        for n in [1, 10, 50] {
            try check([])
            let dir = base.appendingPathComponent(String(n))
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let files = (0..<n).map { dir.appendingPathComponent("fixture-\($0).docx") }
            for file in files { try fm.copyItem(at: resources.appendingPathComponent("EditorSeeds/blank.docx"), to: file) }
            let expected = Set(files.map(\.path))
            _ = try await NSWorkspace.shared.open(files, withApplicationAt: word, configuration: config)
            for _ in 0..<100 {
                if try paths() == expected { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try check(expected)
            let edit = """
                on run argv
                    tell application id "com.microsoft.Word"
                        repeat with argIndex from 1 to (count argv) by 2
                            set expectedPath to item argIndex of argv
                            set d to document (item (argIndex + 1) of argv)
                            set originalPath to full name of d as text
                            if originalPath does not start with "/" then set originalPath to POSIX path of (originalPath as alias)
                            if originalPath is not expectedPath then error "Different open original"
                            set content of text object of d to "Performance fixture edit"
                        end repeat
                    end tell
                end run
                """
            let arguments = files.flatMap { [$0.path, $0.lastPathComponent] }
            _ = try editorTool("/usr/bin/osascript", ["-e", edit] + arguments)
            let now = { ProcessInfo.processInfo.systemUptime }
            let start = now()
            try await prepareEditorSession(.word, in: dir)
            let prepared = now()
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("editor.json"))) as? [String: Any])
            let entries = try XCTUnwrap(json["items"] as? [[String: Any]])
            guard Set(entries.compactMap { $0["path"] as? String }) == expected, entries.count == n else {
                throw Failure("Unexpected capture. Documents remain open.")
            }
            let closeStart = now()
            try await closeEditorDocuments(.word, in: dir)
            let closed = now()
            try check([])
            for file in files {
                let xml = try editorTool("/usr/bin/unzip", ["-p", file.path, "word/document.xml"])
                XCTAssertTrue(String(decoding: xml, as: UTF8.self).contains("Performance fixture edit"))
            }
            let resumeStart = now()
            let firstRestore = try await beginEditorSessionRestore(.word, from: dir)
            guard case .finished(0) = firstRestore else { throw Failure("The benchmark restore did not complete.") }
            let resumed = now()
            try check(expected)
            let repeatStart = now()
            let repeatRestore = try await beginEditorSessionRestore(.word, from: dir)
            guard case .finished(0) = repeatRestore else { throw Failure("The repeat benchmark restore did not complete.") }
            let repeated = now()
            try check(expected)
            print(String(format: "Word %d files: prepare %.2f close %.2f reopen %.2f repeat %.2f seconds",
                         n, prepared-start, closed-closeStart, resumed-resumeStart, repeated-repeatStart))
            // Every close checks the full path and saved flag on its own named fixture.
            let close = edit.replacingOccurrences(of: "set content of text object of d to \"Performance fixture edit\"",
                                                  with: "if not saved of d then error \"Fixture was edited\"\nclose d saving yes")
            _ = try editorTool("/usr/bin/osascript", ["-e", close] + arguments)
            try check([])
            try fm.removeItem(at: dir)
        }
        try fm.removeItem(at: base)
    }
}
