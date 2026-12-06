import AppKit
import JavaScriptCore
import XCTest
@testable import OfficeResume

final class OutlookSessionTests: XCTestCase {
    func testScriptableDraftRequiresDraftsMembershipAndAnEditableWindow() throws {
        let script = try XCTUnwrap(Bundle.module.url(forResource: "outlook", withExtension: "js"))
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "Script exception") }
        js.evaluateScript("var ObjC = { import: function() {} };")
        js.evaluateScript(try String(contentsOf: script, encoding: .utf8))
        js.evaluateScript("""
            let folder = 99, windowClass = 'draftWindow';
            const item = { class: () => 'outgoingMessage', exists: () => true, id: () => 10,
                account: () => ({id: () => 5, drafts: () => ({id: () => 11})}),
                folder: () => ({id: () => folder}), wasSent: () => false };
            const window = { class: () => windowClass, object: () => item, bounds: () => ({}) };
            const app = { windows: () => [window], messages: {byId: () => item} };
            const state = {version: 1, windows: [{kind: 'draft', id: 10, accountID: 5, bounds: {}}]};
            """)
        XCTAssertEqual(js.evaluateScript("inspect(app, false)[0].kind")?.toString(), "unprotected")
        XCTAssertEqual(js.evaluateScript("resume(app, state, true).skipped")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("folder = 11; windowClass = 'window'; resume(app, state, true).skipped")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("windowClass = 'draftWindow'; resume(app, state, true).restored")?.toInt32(), 1)
    }

    func testComposeVerificationRequiresCapturedFontsAndAttachments() throws {
        let nativeFont = NSAttributedString.Key("AXFont")
        let rich = NSMutableAttributedString(string: "Final edit", attributes: [nativeFont: ["AXFontName": "Aptos"]])
        let plain = try XCTUnwrap(outlookFontFingerprint(rich))
        rich.addAttribute(nativeFont, value: ["AXFontName": "Aptos-Bold", "AXFontBold": true],
                          range: NSRange(location: 0, length: 5))
        let bold = try XCTUnwrap(outlookFontFingerprint(rich))
        XCTAssertNotEqual(plain, bold)
        rich.addAttribute(.init("AXMisspelled"), value: true, range: NSRange(location: 1, length: 2))
        XCTAssertEqual(outlookFontFingerprint(rich), bold)
        let legacy = ["subject": "Fixture", "bodyText": "Final edit", "from": "Fixture account"]
        var fields = legacy
        fields["fontFingerprint"] = bold
        fields["attachmentNames"] = #"["fixture.txt"]"#
        let captured = fields
        XCTAssertTrue(sameCompose(legacy, fields))
        XCTAssertTrue(sameCompose(captured, fields))
        fields["fontFingerprint"] = plain
        XCTAssertFalse(sameCompose(captured, fields))
        fields["fontFingerprint"] = bold
        fields["attachmentNames"] = "[]"
        XCTAssertFalse(sameCompose(captured, fields))
    }

    func testReadOnlyOpenRichReply() throws {
        let env = ProcessInfo.processInfo.environment
        guard let subject = env["OFFICE_RESUME_OBSERVE_REPLY_SUBJECT"],
              let marker = env["OFFICE_RESUME_OBSERVE_REPLY_MARKER"],
              let attachment = env["OFFICE_RESUME_OBSERVE_REPLY_ATTACHMENT"] else {
            throw XCTSkip("Requires an open, disposable rich reply with an attachment.")
        }
        let app = try XCTUnwrap(Office.outlook.running)
        let matches = try windows(app).compactMap { composeText(in: $0) }.filter { $0["subject"] == subject }
        XCTAssertEqual(matches.count, 1)
        let fields = try XCTUnwrap(matches.first)
        XCTAssertTrue(fields["bodyText"]?.contains(marker) == true)
        XCTAssertNotNil(fields["fontFingerprint"])
        let attachmentList = try XCTUnwrap(fields["attachmentNames"]?.data(using: .utf8))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: attachmentList), [attachment])
    }

    func testResumeDisposablePublishedReply() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["OFFICE_RESUME_OUTLOOK_RESTORE_COPY"],
              let subject = env["OFFICE_RESUME_OBSERVE_REPLY_SUBJECT"],
              let marker = env["OFFICE_RESUME_OBSERVE_REPLY_MARKER"] else {
            throw XCTSkip("Requires a published checkpoint for one disposable mailbox reply.")
        }
        let captured = try Data(contentsOf: profileDestination(path))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: captured) as? [String: Any])
        let rows = try XCTUnwrap(object["windows"] as? [[String: Any]])
        let drafts = rows.filter { $0["kind"] as? String != "mainWindow" }
        guard drafts.count == 1, let reply = drafts.first, reply["subject"] as? String == subject,
              reply["verifiedInDrafts"] as? Bool == true,
              (reply["bodyText"] as? String)?.contains(marker) == true else { throw Failure("Unexpected test checkpoint") }
        let directory = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("outlook.json")
        try captured.write(to: file)
        try await restoreOutlookSession(from: file)
        let progressFile = file.appendingPathExtension("progress.json")
        let first = try Data(contentsOf: progressFile)
        try await restoreOutlookSession(from: file)
        XCTAssertEqual(try Data(contentsOf: file), captured)
        XCTAssertEqual(try Data(contentsOf: progressFile), first)
        let app = try XCTUnwrap(Office.outlook.running)
        let windows = try OfficeResume.windows(app).compactMap { composeText(in: $0) }
        XCTAssertEqual(windows.filter { sameCompose(reply, $0) }.count, 1)
    }

    func testDraftRowRequiresExactSubjectAndIgnoresTheRecipientAndTime() {
        let label = "     Office Resume Fixture, Re: Example, with comma,     5:16 PM,         "
        XCTAssertTrue(outlookDraftCellMatches(label, subject: "Re: Example, with comma"))
        XCTAssertFalse(outlookDraftCellMatches(label, subject: "Re: Example"))
        XCTAssertFalse(outlookDraftCellMatches(label, subject: "with comma"))
        XCTAssertFalse(outlookDraftCellMatches(label, subject: "Office Resume Fixture"))
        XCTAssertFalse(outlookDraftCellMatches(label, subject: ""))
        XCTAssertFalse(outlookDraftCellMatches("Today", subject: "Today"))
    }

    func testUnresponsiveOutlookAutomationHasADeadline() {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        helper.arguments = ["30"]
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try runOutlookAutomation(helper, timeout: .milliseconds(200))) { error in
            XCTAssertTrue(error.localizedDescription.contains("retry"))
        }
        XCTAssertFalse(helper.isRunning)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 5)
    }

    func testPartialRetryOnlyRecognizesTheRecordedComposeWindow() throws {
        let verified = LiveWindow(launch: 1000, number: 41)
        var progress = OutlookRestoreProgress(checkpointHash: "first")
        progress.windows[1] = verified
        let saved = try JSONDecoder().decode(OutlookRestoreProgress.self, from: JSONEncoder().encode(progress))
        XCTAssertTrue(saved.recognizes(index: 1, hash: "first", window: verified))
        XCTAssertFalse(saved.recognizes(index: 2, hash: "first", window: verified))
        XCTAssertFalse(saved.recognizes(index: 1, hash: "new", window: verified))
        XCTAssertFalse(saved.recognizes(index: 1, hash: "first", window: .init(launch: 2000, number: 41)))
        XCTAssertFalse(saved.recognizes(index: 1, hash: "first", window: .init(launch: 1000, number: 42)))
        XCTAssertFalse(saved.recognizes(index: 1, hash: "first", window: nil))
    }

    func testVerifiedDraftUnavailableAfterRelaunch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["OFFICE_RESUME_OUTLOOK_TEST_FALLBACK"],
              let missing = env["OFFICE_RESUME_OUTLOOK_TEST_SUBJECT"],
              let available = env["OFFICE_RESUME_OUTLOOK_TEST_OTHER_SUBJECT"] else {
            throw XCTSkip("Requires a captured disposable draft missing from the native Drafts list.")
        }
        let file = try profileDestination(path), original = try Data(contentsOf: file)
        let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        let entries = try XCTUnwrap(state["windows"] as? [[String: Any]])
        let items = entries.filter { $0["kind"] as? String != "mainWindow" }
        guard items.count == 2, Set(items.compactMap { $0["subject"] as? String }) == Set([missing, available]),
              items.allSatisfy({ $0["verifiedInDrafts"] as? Bool == true }) else {
            throw Failure("The fallback checkpoint contains an unexpected item.")
        }
        do {
            try await restoreOutlookSession(from: file)
            XCTFail("Outlook exposed both drafts. Exercise the positive round trip instead.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Resume Office can retry"))
        }
        let process = try XCTUnwrap(Office.outlook.running)
        let live = try windows(process).compactMap { composeText(in: $0)?["subject"] }
        XCTAssertEqual(live.filter { $0 == available }.count, 1)
        XCTAssertFalse(live.contains(missing))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    // Run only against an already-open disposable, recipient-free or reserved-address test
    // compose window. Inspect the checkpoint and abort before closing for every other item.
    func testDisposableOutlookRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let subject = env["OFFICE_RESUME_OUTLOOK_TEST_SUBJECT"],
              let marker = env["OFFICE_RESUME_OUTLOOK_TEST_MARKER"],
              !subject.isEmpty, !marker.isEmpty else { throw XCTSkip("Requires a disposable Outlook compose fixture") }
        var fixtures = [subject: marker]
        if let otherSubject = env["OFFICE_RESUME_OUTLOOK_TEST_OTHER_SUBJECT"],
           let otherMarker = env["OFFICE_RESUME_OUTLOOK_TEST_OTHER_MARKER"], !otherSubject.isEmpty, !otherMarker.isEmpty {
            fixtures[otherSubject] = otherMarker
        }
        func matchesFixtures(_ editors: [[String: String]]) -> Bool {
            guard Set(editors.compactMap { $0["subject"] }) == Set(fixtures.keys),
                  editors.count == fixtures.count else { return false }
            return editors.allSatisfy { editor in
                guard let subject = editor["subject"], let expected = fixtures[subject] else { return false }
                return editor["bodyText"]?.contains(expected) == true
            }
        }
        if let interrupted = env["OFFICE_RESUME_OUTLOOK_TEST_RETRY"] {
            let checkpoint = try profileDestination(interrupted)
            let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: checkpoint)) as? [String: Any])
            let entries = try XCTUnwrap(state["windows"] as? [[String: Any]])
            let items = entries.filter { $0["kind"] as? String != "mainWindow" }
            guard matchesFixtures(items.map { $0.compactMapValues { $0 as? String } }) else {
                throw Failure("Unexpected retry fixture.")
            }
            try await restoreOutlookSession(from: checkpoint)
        }
        let directory = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let capture = directory.appendingPathComponent("outlook.json")
        guard let process = Office.outlook.running else { throw Failure("Open the Outlook test fixture first.") }
        let compose = try windows(process).compactMap { composeText(in: $0) }
        guard matchesFixtures(compose) else { throw Failure("The disposable compose fixtures are not isolated.") }
        try prepareOutlookSession(at: capture)
        let checkpoint = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: capture)) as? [String: Any])
        let entries = try XCTUnwrap(checkpoint["windows"] as? [[String: Any]])
        let drafts = entries.filter { $0["kind"] as? String != "mainWindow" }
        guard matchesFixtures(drafts.map { $0.compactMapValues { $0 as? String } }),
              drafts.allSatisfy({ $0["verifiedInDrafts"] as? Bool == true }) else {
            throw Failure("An unexpected Outlook item is open.")
        }
        try validateOutlookBeforeQuit(at: capture)
        guard process.terminate() else { throw Failure("Outlook declined to exit.") }
        for _ in 0..<100 where !process.isTerminated { try await Task.sleep(nanoseconds: 100_000_000) }
        guard process.isTerminated else { throw Failure("Outlook remained open.") }
        try await restoreOutlookSession(from: capture)
        try await restoreOutlookSession(from: capture)
        let restored = try windows(XCTUnwrap(Office.outlook.running)).compactMap { composeText(in: $0) }
        XCTAssertEqual(restored.sorted { $0["subject"]! < $1["subject"]! },
                       compose.sorted { $0["subject"]! < $1["subject"]! })
        try FileManager.default.removeItem(at: directory)
    }
}
