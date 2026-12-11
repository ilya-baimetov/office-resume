import AppKit
import JavaScriptCore
import XCTest
@testable import OfficeResume

final class OutlookSessionTests: XCTestCase {
    func testOutlookRestoreWaitsForWindowBeforeAutomationAndStillRestoresDraftAfterTimeout() async throws {
        let entries: [OutlookEntry] = [["kind": "mainWindow"], ["kind": "draftText"]]
        var events: [String] = []
        let windows = try await planOutlookWindowRecovery(entries, waitForWindow: {
            events.append("window ready")
        }, automation: {
            events.append("permission")
            return .unavailable("Automation permission check timed out.")
        }, scripted: {
            XCTFail("A timeout must not dispatch a script")
            return OutlookWindowRecovery(skipped: 0, folders: [])
        }, accessibility: {
            events.append("Accessibility")
            return OutlookWindowRecovery(skipped: 1, folders: [])
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let skippedDrafts = try restoreOutlookDrafts(entries, progressURL: directory.appendingPathComponent("progress.json"),
                                                     hash: "saved", restore: { index, _, _, _ in
            XCTAssertEqual(index, 1)
            events.append("draft")
            return LiveWindow(launch: 1000, number: 1)
        }, onDraftSkip: { _, _ in XCTFail("The draft should still be attempted") })
        XCTAssertEqual(events, ["window ready", "permission", "Accessibility", "draft"])
        XCTAssertEqual(windows.skipped + skippedDrafts, 1)
    }

    func testOutlookRestoreUsesAutomationOnlyForScriptableEntries() async throws {
        var waits = 0
        var probes = 0
        var scripts = 0
        for entries: [OutlookEntry] in [[], [["kind": "draftText"]], [["kind": "mainWindow"]]] {
            let recovered = try await planOutlookWindowRecovery(entries, waitForWindow: { waits += 1 }, automation: {
                probes += 1
                return .allowed
            }, scripted: {
                scripts += 1
                return OutlookWindowRecovery(skipped: 0, folders: [])
            }, accessibility: {
                XCTFail("Allowed access should use the scripted restore")
                return OutlookWindowRecovery(skipped: 1, folders: [])
            })
            XCTAssertEqual(recovered.skipped, 0)
        }
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(scripts, 1)
    }

    func testOutlookAccessibilityFallbackMatchesExistingWindowsWithoutGuessing() throws {
        func window(_ title: String, _ x: Double, view: String = "mail view") -> OutlookEntry {
            ["kind": "mainWindow", "view": view, "title": title, "bounds": ["x": x, "y": 20, "width": 700, "height": 600]]
        }
        let saved = [
            window("Inbox", 10), window("Calendar", 20, view: "calendar view"),
            window("Archive", 30), window("Drafts", 40), window("Sent", 50), window("Inbox", 60),
        ]
        let live = [
            window("Inbox", 60), window("Inbox", 10), window("Calendar", 20, view: "calendar view"),
            window("Archive", 90), window("Drafts", 91), window("Drafts", 92),
        ]
        var reads = 0
        let matches = matchAccessibleOutlookWindows(saved: saved, windows: Array(live.indices)) { index in
            reads += 1
            return OutlookWindowKey(live[index])
        }
        XCTAssertEqual(reads, live.count)
        XCTAssertEqual(matches.map(\.index), [0, 1, 5, 2])
        XCTAssertEqual(matches.map(\.window), [1, 2, 0, 3])
    }

    func testScriptableDraftRequiresDraftsMembershipAndAnEditableWindow() throws {
        let script = try XCTUnwrap(Bundle.module.url(forResource: "outlook", withExtension: "js"))
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "Script exception") }
        js.evaluateScript("var ObjC = { import: function() {} }; function delay(_) {}")
        js.evaluateScript(try String(contentsOf: script, encoding: .utf8))
        js.evaluateScript("""
            let folder = 99, accountID = 5, windowClass = 'draftWindow';
            const item = { class: () => 'outgoingMessage', exists: () => true, id: () => 10,
                account: () => ({id: () => accountID, drafts: () => ({id: () => 11})}),
                folder: () => ({id: () => folder}), wasSent: () => false };
            const window = { class: () => windowClass, object: () => item, bounds: () => ({}) };
            const app = { windows: () => [window], messages: {byId: () => item} };
            const state = {version: 1, windows: [{kind: 'draft', id: 10, accountID: 5, bounds: {}}]};
            """)
        XCTAssertEqual(js.evaluateScript("inspect(app, false)[0].kind")?.toString(), "unprotected")
        XCTAssertEqual(js.evaluateScript("resume(app, state, 'planned-restore').skipped")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("folder = 11; windowClass = 'window'; resume(app, state, 'planned-restore').skipped")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("windowClass = 'draftWindow'; resume(app, state, 'planned-restore').restored")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("accountID = 6; resume(app, state, 'planned-restore').skipped")?.toInt32(), 1)
        js.evaluateScript("accountID = 5")
        // Automatic restore skips draftText entries for the native Swift AX restorer.
        XCTAssertEqual(js.evaluateScript("resume(app, {version: 1, windows: [{kind: 'draftText', subject: 'Hi'}]}, 'automatic-restore').skipped")?.toInt32(), 0)
        // Legacy prepare saves before reading item.id() so a newly assigned ID is captured.
        js.evaluateScript("""
            let saved = false;
            const mutableItem = { class: () => 'outgoingMessage', exists: () => true, id: () => 10,
                account: () => ({id: () => 5, drafts: () => ({id: () => 11})}),
                folder: () => ({id: () => 11}), wasSent: () => false,
                subject: () => 'Sub', content: () => 'Body',
                toRecipients: () => [], ccRecipients: () => [], bccRecipients: () => [], attachments: () => [] };
            const replacement = Object.assign({}, mutableItem, {id: () => 42});
            const mutableWin = { class: () => 'draftWindow', object: () => saved ? replacement : mutableItem, bounds: () => ({}) };
            const saveApp = { windows: () => [mutableWin], save: () => { saved = true; } };
            """)
        XCTAssertEqual(js.evaluateScript("inspect(saveApp, true)[0].id")?.toInt32(), 42)
        XCTAssertEqual(js.evaluateScript("mutableItem.id()")?.toInt32(), 10)
        js.evaluateScript("""
            window.bounds = () => ({});
            const saves = [];
            const partlySaveable = { windows: () => [window, mutableWin], save: w => {
                saves.push(w === window ? 10 : 42);
                if (w === window) throw new Error('draft save failed');
            }};
            const receipts = inspect(partlySaveable, true);
            """)
        XCTAssertEqual(js.evaluateScript("receipts.map(r => r.kind).join(',')")?.toString(), "unprotected,draft")
        XCTAssertEqual(js.evaluateScript("saves.join(',')")?.toString(), "10,42")
        js.evaluateScript("""
            let requested = 0, openWindows = [];
            const partlyRestorable = { windows: () => openWindows, messages: {
                byId: id => id === 10 ? item : {exists: () => false}
            }, open: () => {
                requested++; openWindows = [window]; throw new Error('reply lost after open');
            }};
            const resumed = resume(partlyRestorable, {version: 1, windows: [
                {kind: 'draft', id: 11, accountID: 5, bounds: {}}, state.windows[0]
            ]}, 'planned-restore');
            """)
        XCTAssertEqual(js.evaluateScript("resumed.skipped")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("resumed.restored")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("requested")?.toInt32(), 1)
    }

    func testOutlookRecoversRepeatedMailWindowsIndependentlyWithOneCreation() throws {
        let script = try XCTUnwrap(Bundle.module.url(forResource: "outlook", withExtension: "js"))
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "Script exception") }
        js.evaluateScript("var ObjC = { import() {} }; function delay(_) {}")
        js.evaluateScript(try String(contentsOf: script, encoding: .utf8))
        js.evaluateScript("""
            const mail = (x, title) => ({kind: 'mainWindow', view: 'mail view', title,
                folderPath: ['Work', title], bounds: {x, y: 20, width: 700, height: 600}});
            const saved = {version: 1, windows: [mail(10, 'Inbox'), mail(30, 'Drafts')]};
            let writes = [], failPlacement = -1;
            function window(id, entry) {
                let bounds = entry.bounds;
                return {id: () => id, view: () => entry.view, name: () => entry.title,
                    get bounds() { return () => bounds; },
                    set bounds(value) {
                        writes.push(id);
                        if (id === failPlacement) throw Error('Transient placement failure');
                        bounds = value;
                    }};
            }
            let reads = 0, inputs = 0, openReplyLost = false;
            let live = [window(11, saved.windows[1]), window(10, saved.windows[0])];
            function inventory() { reads++; return live.slice(); }
            inventory.push = draft => {
                inputs++;
                live.unshift(window(55, mail(90, 'Inbox')));
                if (openReplyLost) throw Error('The open reply was lost');
            };
            const app = {mainWindows: inventory, MainWindow: function(properties) { return properties; }};
            """)
        XCTAssertEqual(js.evaluateScript("resume(app, saved, 'planned-restore').restored")?.toInt32(), 2)
        XCTAssertEqual(js.evaluateScript("reads")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("writes.length")?.toInt32(), 0)
        js.evaluateScript("live = [window(11, saved.windows[1])]; reads = 0; openReplyLost = true;")
        XCTAssertEqual(js.evaluateScript("var result = resume(app, saved, 'planned-restore'); result.restored")?.toInt32(), 2)
        XCTAssertEqual(js.evaluateScript("result.skipped")?.toInt32(), 0)
        XCTAssertEqual(js.evaluateScript("inputs")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("reads")?.toInt32(), 3)
        XCTAssertEqual(js.evaluateScript("writes.join(',')")?.toString(), "55")
        XCTAssertEqual(js.evaluateScript("result.folders.map(row => row.index).sort().join(',')")?.toString(), "0,1")
        js.evaluateScript("live = [window(11, saved.windows[1]), window(10, mail(90, 'Inbox'))]; failPlacement = 10; writes = [];")
        XCTAssertEqual(js.evaluateScript("var partial = resume(app, saved, 'planned-restore'); partial.restored")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("partial.skipped")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("writes.join(',')")?.toString(), "10,10")
        XCTAssertEqual(js.evaluateScript("partial.folders[0].index")?.toInt32(), 1)
    }

    func testDuplicateDraftsFoldersPreferMatchingInlineThenFirstClearWindow() throws {
        for candidates in [[1, 2], [2, 1]] {
            var needsClear: [Bool] = []
            XCTAssertEqual(try preferredOutlookDraftFolder(candidates, window: { $0 }) { _, needed in
                needsClear.append(needed)
                return needed ? .clear : .unavailable
            }, candidates.first)
            XCTAssertEqual(needsClear, [true, false])
            XCTAssertEqual(try preferredOutlookDraftFolder(candidates, window: { $0 }) { row, _ in
                row == 2 ? .matchingInline : .clear
            }, 2)
            XCTAssertEqual(try preferredOutlookDraftFolder(candidates, window: { $0 }) { row, _ in
                row == 2 ? .clear : .unavailable
            }, 2)
            XCTAssertThrowsError(try preferredOutlookDraftFolder(candidates, window: { $0 }) { _, _ in .unavailable })
        }
        XCTAssertThrowsError(try preferredOutlookDraftFolder([1, 2], window: { _ in 1 }) { _, _ in
            XCTFail("Ambiguous rows in the same window should not be inspected")
            return .clear
        })
        XCTAssertEqual(try preferredOutlookDraftFolder([1], window: { $0 }) { _, _ in
            XCTFail("The single folder's safety is checked before use")
            return .unavailable
        }, 1)
    }

    func testDuplicateDraftsRequireAnExactAndUniquePreview() throws {
        let expected = "Current body"
        let other = "Different body"
        let candidates = [101, 102]
        for ordered in [candidates, Array(candidates.reversed())] {
            XCTAssertEqual(try uniqueOutlookDraft(ordered, expected: expected) { $0 == 102 ? expected : other }, 102)
        }
        XCTAssertThrowsError(try uniqueOutlookDraft(candidates, expected: expected) { _ in expected })
        XCTAssertThrowsError(try uniqueOutlookDraft(candidates, expected: expected) { _ in other })
        XCTAssertThrowsError(try uniqueOutlookDraft(candidates, expected: expected) {
            if $0 == 102 { throw Failure("Outlook has no verified preview for this candidate") }
            return expected
        })
        XCTAssertThrowsError(try uniqueOutlookDraft([1, 2, 3, 4, 5], expected: expected) { _ in
            XCTFail("Excessive ambiguous rows must stay untouched")
            return expected
        })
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
        let lastFirst = "     Smith, John, Quarterly Review,     5:16\u{202F}PM,         "
        XCTAssertTrue(outlookDraftCellMatches(lastFirst, subject: "Quarterly Review", recipients: ["Smith, John"]))
        let multi = "     Alice, Bob, Status Update,     5:16\u{202F}PM,         "
        XCTAssertTrue(outlookDraftCellMatches(multi, subject: "Status Update", recipients: ["Alice\nBob"]))
        let longerSubject = "     Smith, John, Last Month, Quarterly Review,     5:16 PM,         "
        XCTAssertEqual([lastFirst, longerSubject].filter {
            outlookDraftCellMatches($0, subject: "Quarterly Review", recipients: ["Smith, John"])
        }, [lastFirst])
    }

    func testBlankSubjectDraftUsesAccountRecipientAndBodyIdentity() throws {
        let first: OutlookEntry = ["kind": "draftText", "subject": "", "title": "Untitled • Work",
                                   "bodyText": "First version", "from": "owner@example.test"]
        let second: OutlookEntry = ["kind": "draftText", "subject": "", "title": "Untitled • Work",
                                    "bodyText": "Second version", "from": "owner@example.test"]
        XCTAssertEqual(try accountForDraft(first), "Work")
        XCTAssertEqual(try accountForDraft(["subject": "", "from": "owner@example.test"]), "owner@example.test")
        XCTAssertThrowsError(try accountForDraft(["title": "Untitled • Work"]))
        XCTAssertTrue(outlookDraftCellMatches("(no recipient), ,     10:00 AM,     ", subject: ""))
        XCTAssertTrue(outlookDraftCellMatches("(no recipient), (No Subject),     10:00 AM,     ", subject: ""))
        XCTAssertTrue(outlookDraftCellMatches("     Smith, John, (no subject),     Today,     ", subject: "", recipients: ["Smith, John"]))
        XCTAssertFalse(outlookDraftCellMatches("Smith, John, (no subject),     Today,     ", subject: "", recipients: ["John"]))
        XCTAssertFalse(outlookDraftCellMatches("(no recipient), Proposal,     10:00 AM,     ", subject: ""))
        XCTAssertEqual(try uniqueOutlookDraft([first["bodyText"] as! String, second["bodyText"] as! String],
                                             expected: "Second version") { $0 }, "Second version")

        var entries = [first, second]
        var attempts = 0
        XCTAssertEqual(try saveOutlookDrafts(&entries) { _, _ in attempts += 1 }, 0)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(entries.allSatisfy { $0["verifiedInDrafts"] as? Bool == true })
        entries = [first, first]
        XCTAssertEqual(try saveOutlookDrafts(&entries) { _, _ in XCTFail("Ambiguous drafts must stay untouched") }, 2)
    }

    func testUnmatchedBlankDraftTextPreservesPriorVersionsAtTheSameCheckpoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let checkpoint = root.appendingPathComponent("outlook.json")
        let original = ["subject": "", "bodyText": "Original text"]
        let later = ["subject": "", "bodyText": "Later text"]
        let first = try recoverOutlookDraftText(original, index: 0, from: checkpoint, preserveVersions: true)
        let second = try recoverOutlookDraftText(later, index: 0, from: checkpoint, preserveVersions: true)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try recoverOutlookDraftText(original, index: 0, from: checkpoint, preserveVersions: true), first)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "Subject: \n\nOriginal text")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "Subject: \n\nLater text")
    }

    func testInlineDraftAccountResolutionAndSafeFontFingerprintAndRetryRecovery() throws {
        XCTAssertEqual(try accountForDraft(["subject": "Hello", "title": "Hello", "inline": true, "accountLabel": "work@example.com"]), "work@example.com")
        XCTAssertEqual(try accountForDraft(["subject": "Hello", "title": "Hello", "inline": true, "from": "me@example.com"]), "me@example.com")
        XCTAssertEqual(try accountForDraft(["subject": "Hello", "title": "Hello • work@example.com"]), "work@example.com")

        // Non-JSON values inside AXFont must be stripped rather than throwing an ObjC exception.
        let nativeFont = NSAttributedString.Key("AXFont")
        let rich = NSAttributedString(string: "Safe", attributes: [
            nativeFont: ["AXFontName": "Aptos", "Color": NSColor.red, "BadNumber": Double.nan] as [String: Any]
        ])
        XCTAssertNotNil(outlookFontFingerprint(rich))

        // Recovering draft text twice from the same checkpoint must succeed idempotently.
        let dir = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let checkpoint = dir.appendingPathComponent("outlook.json")
        let payload: [String: Any] = [
            "version": 1,
            "windows": [["kind": "draftText", "subject": "Retry Test", "bodyText": "Body content"]]
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: checkpoint)
        let first = try recoverOutlookDraftText(from: checkpoint)
        let second = try recoverOutlookDraftText(from: checkpoint)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 1)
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

    func testOutlookDeadlineStillAppliesAfterBothPipesClose() {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "exec 1>&- 2>&-; exec /bin/sleep 3"]
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try runOutlookAutomation(helper, timeout: .milliseconds(100)))
        XCTAssertFalse(helper.isRunning)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testCancelledCaptureCannotLaunchAndRunningCaptureIsStopped() throws {
        func child() -> Process {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sleep")
            task.arguments = ["3"]
            return task
        }
        let early = OutlookCaptureLaunch(), first = child()
        early.cancel()
        XCTAssertThrowsError(try runOutlookAutomation(first, timeout: .seconds(2), launch: early)) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertFalse(first.isRunning)
        let late = OutlookCaptureLaunch(), second = child()
        try late.start(second)
        late.cancel()
        second.waitUntilExit()
        XCTAssertEqual(second.terminationReason, .uncaughtSignal)
    }

    func testSelectionChangeDuringMenuLookupPreventsDispatch() {
        var selected = "original", pressed = false
        XCTAssertThrowsError(try dispatchOutlookCommand {
            selected = "another draft"
            return { pressed = true }
        } confirm: {
            guard selected == "original" else { throw Failure("Selection changed") }
        })
        XCTAssertFalse(pressed)
    }

    func testAttachmentScopeDistinguishesAbsentOwnedAndUncertainGrids() {
        func observed(_ grids: [[String]], body: [String] = ["body", "compose", "main"]) -> String {
            switch outlookAttachmentScope(subject: ["subject", "compose", "main"], body: body,
                                         grids: grids, window: "main", hasMailbox: true) {
            case .grid(let grid): return grid
            case .empty: return "empty"
            case .unknown: return "unknown"
            }
        }
        XCTAssertEqual(observed([]), "empty")
        XCTAssertEqual(observed([["attached", "compose", "main"]]), "attached")
        XCTAssertEqual(observed([["other", "preview", "main"]]), "unknown")
        XCTAssertEqual(observed([["other", "preview", "main"], ["attached", "compose", "main"]]), "attached")
        XCTAssertEqual(observed([["first", "compose", "main"], ["second", "compose", "main"]]), "unknown")
        XCTAssertEqual(observed([["ambiguous", "main"]], body: ["body", "main"]), "unknown")
        XCTAssertFalse(sameCompose(["subject": "draft", "attachmentOwnership": "unknown"], ["subject": "draft", "attachmentNames": "[]"]))
    }

    func testFailedDraftSaveRetriesVerificationAndVisitsTheNextDraft() throws {
        var entries: [OutlookEntry] = ["First", "Second"].map {
            ["kind": "draftText", "subject": $0, "title": $0 + " • Work"]
        }
        var issued: [String] = [], attempts: [String] = []
        let failed = try saveOutlookDrafts(&entries) { entry, dispatched in
            let subject = try XCTUnwrap(entry["subject"] as? String)
            attempts.append(subject)
            if !dispatched { issued.append(subject); dispatched = true }
            if subject == "First" { throw Failure("Still saving") }
        }
        XCTAssertEqual(attempts, ["First", "First", "Second"])
        XCTAssertEqual(issued, ["First", "Second"])
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(entries.compactMap { $0["verifiedInDrafts"] as? Bool }, [false, true])
    }

    func testFinalOutlookInventoryKeepsUserFolderAndDraftReceipt() throws {
        let inbox: OutlookEntry = ["kind": "mainWindow", "view": "mail view", "title": "Inbox • Work", "folderPath": ["Work", "Inbox"]]
        let archive: OutlookEntry = ["kind": "mainWindow", "view": "mail view", "title": "Archive • Work", "folderPath": ["Work", "Archive"]]
        let saved: OutlookEntry = ["kind": "draftText", "subject": "Proposal", "verifiedInDrafts": true]
        let live: OutlookEntry = ["kind": "draftText", "subject": "Proposal"]
        let final = try finalOutlookEntries(saved: [inbox, saved], live: [live, archive])
        XCTAssertEqual(final[0]["folderPath"] as? [String], ["Work", "Archive"])
        XCTAssertEqual(final[0]["title"] as? String, "Archive • Work")
        XCTAssertEqual(final[1]["verifiedInDrafts"] as? Bool, true)
        XCTAssertThrowsError(try finalOutlookEntries(saved: [inbox, saved], live: [archive]))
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

    func testQuitRechecksMailboxAfterSuccessfulDraftCapture() throws {
        var entries: [OutlookEntry] = [["kind": "draftText", "subject": "Proposal", "title": "Proposal • Work"]]
        var folders = ["Work": "Drafts", "Other": "Drafts"]
        func verify(_ entry: OutlookEntry) throws {
            guard folders[try accountForDraft(entry)] == "Drafts" else { throw Failure("Draft moved") }
        }
        XCTAssertEqual(try saveOutlookDrafts(&entries) { entry, _ in try verify(entry) }, 0)
        var finalized: [OutlookEntry]?
        try validateOutlookBeforeQuit(
            saved: entries,
            verifyMailbox: verify,
            inspectLive: { ([["kind": "draftText", "subject": "Proposal", "title": "Proposal • Work"]], [1]) },
            currentWindows: { [1] },
            isDraftSaved: { _, _ in true },
            recheckContents: { _, _ in },
            writeFinal: { finalized = $0 }
        )
        XCTAssertEqual(finalized?.count, 1)

        // Issue 2: once moved out of Drafts after capture, production quit validation must abort and keep Outlook open.
        folders["Work"] = "Archive"
        finalized = nil
        XCTAssertThrowsError(try validateOutlookBeforeQuit(
            saved: entries,
            verifyMailbox: verify,
            inspectLive: { ([["kind": "draftText", "subject": "Proposal", "title": "Proposal • Work"]], [1]) },
            currentWindows: { [1] },
            isDraftSaved: { _, _ in true },
            recheckContents: { _, _ in },
            writeFinal: { finalized = $0 }
        ))
        XCTAssertNil(finalized)
    }

    func testFinalQuitRejectsOutlookWindowOpenedDuringInventory() throws {
        try verifyUnchangedOutlookWindows(initial: [1, 2], current: [2, 1])
        XCTAssertThrowsError(try verifyUnchangedOutlookWindows(initial: [1, 2], current: [1, 2, 3]))
        XCTAssertThrowsError(try verifyUnchangedOutlookWindows(initial: [1, 2], current: [1]))
        XCTAssertThrowsError(try verifyUnchangedOutlookWindows(initial: [1, 2], current: [1, 3]))
    }

    func testFolderRestoreBindsOnlyIndependentUnambiguousMailWindows() throws {
        let mail: OutlookEntry = ["kind": "mainWindow", "view": "mail view", "title": "Inbox", "bounds": bounds,
                                  "folderPath": ["Work", "Inbox"]]
        let other: OutlookEntry = ["kind": "mainWindow", "view": "mail view", "title": "Archive", "bounds": bounds,
                                   "folderPath": ["Work", "Archive"]]
        var first = mail
        first["index"] = 0
        var second = other
        second["index"] = 1
        let keys = [1: try XCTUnwrap(OutlookWindowKey(mail)), 2: try XCTUnwrap(OutlookWindowKey(other))]
        var reads = 0
        let targets = outlookFolderTargets(saved: [mail, other], bindings: [first, second], windows: [2, 1]) {
            reads += 1
            return keys[$0]
        }
        XCTAssertEqual(targets.map(\.window), [1, 2])
        XCTAssertEqual(targets.map(\.path), [["Work", "Inbox"], ["Work", "Archive"]])
        XCTAssertEqual(reads, 2)
        let remaining = outlookFolderTargets(saved: [mail, other], bindings: [first, second], windows: [2, 1, 1]) { keys[$0] }
        XCTAssertEqual(remaining.map(\.window), [2])
        let duplicate = outlookFolderTargets(saved: [mail, other], bindings: [first, first, second], windows: [2, 1]) { keys[$0] }
        XCTAssertEqual(duplicate.map(\.window), [2])
    }

    func testFolderSelectionWritesOnceAndReadsAgainOnlyAfterAChangeOrDeadline() throws {
        let path = ["Work", "Inbox"]
        var writes = 0
        for observed in [nil, ["Work", "Archive"]] as [[String]?] {
            XCTAssertThrowsError(try selectOutlookFolder(path, beforeSelection: {}, select: { writes += 1; return true },
                selectedPath: { observed }, waitForChange: { _ in XCTFail("Zero deadline"); return false }, timeout: 0))
        }

        var reads = 0, changes = 0
        try selectOutlookFolder(path, beforeSelection: {}, select: { writes += 1; return true }, selectedPath: {
            reads += 1
            if reads == 1 { throw Failure("Sidebar is being rebuilt") }
            return path
        }, waitForChange: { _ in changes += 1; return true })
        XCTAssertEqual(writes, 3)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(changes, 1)

        reads = 0
        try selectOutlookFolder(path, beforeSelection: {}, select: { writes += 1; return true }, selectedPath: {
            reads += 1
            return reads == 2 ? path : nil
        }, waitForChange: { _ in false })
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(writes, 4)
    }

    func testQuitWithholdsCheckpointWhenWindowOpensDuringLastDraftRead() {
        var windows = [1], published = false
        let entries: [OutlookEntry] = [["kind": "draftText", "subject": "Draft",
                                        "title": "Draft • Work", "accountLabel": "Work", "verifiedInDrafts": true]]
        XCTAssertThrowsError(try validateOutlookBeforeQuit(saved: entries, verifyMailbox: { _ in },
            inspectLive: { (entries, windows) }, currentWindows: { windows }, isDraftSaved: { _, _ in
                windows.append(2)
                return true
            }, recheckContents: { _, _ in }, writeFinal: { _ in published = true })) { error in
                XCTAssertTrue(error.localizedDescription.contains("window opened or closed"))
            }
        XCTAssertFalse(published)
    }

    func testQuitRechecksMembershipAfterDurableWriteBeforeTerminating() async throws {
        let rows: [OutlookEntry] = [["kind": "mainWindow", "view": "mail view"]]
        var windows = [1], reads = 0
        let verifyBeforeTermination = try validateOutlookBeforeQuit(saved: rows, verifyMailbox: { _ in XCTFail() },
            inspectLive: { (rows, windows) }, currentWindows: { reads += 1; return windows },
            isDraftSaved: { _, _ in XCTFail(); return false }, recheckContents: { _, _ in },
            writeFinal: { _ in windows.append(2) })
        var requests: [Bool] = []
        let warnings = try await finishPlannedQuit(prepareForExit: verifyBeforeTermination) { force in
            requests.append(force)
            return true
        }
        XCTAssertEqual(requests, [false])
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(reads, 2)
    }

    func testQuitReportsDraftChangesDuringTheWriteButStillTerminates() async throws {
        let draft: OutlookEntry = ["kind": "draftText", "subject": "Draft", "bodyText": "original",
                                   "title": "Draft • Work", "accountLabel": "Work", "verifiedInDrafts": true]
        var body = "original"
        let verify = try validateOutlookBeforeQuit(saved: [draft], verifyMailbox: { _ in },
            inspectLive: { ([draft], [1]) }, currentWindows: { [1] }, isDraftSaved: { _, _ in true },
            recheckContents: { entries, _ in
                try verifyOutlookDraftUnchanged(entries[0], fields: ["subject": "Draft", "bodyText": body])
            }, writeFinal: { _ in body = "edited" })
        var steps = [String]()
        let warnings = try await finishPlannedQuit(prepareForExit: {
            steps.append("verify")
            try verify()
        }, requestExit: { force in
            XCTAssertFalse(force)
            steps.append("quit")
            return true
        })
        XCTAssertEqual(steps, ["verify", "quit"])
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("draft changed"))

    }

    func testUnidentifiedMainWindowDoesNotBlockAnExactMailMatch() throws {
        let script = try XCTUnwrap(Bundle.module.url(forResource: "outlook", withExtension: "js"))
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, error in XCTFail(error?.toString() ?? "Script exception") }
        js.evaluateScript("var ObjC = { import() {} }; function delay(_) {}")
        js.evaluateScript(try String(contentsOf: script, encoding: .utf8))
        js.evaluateScript("""
            const mailbox = {name: () => 'Inbox', bounds: () => ({x: 0, y: 0, width: 400, height: 500}), view: () => 'mail view'};
            const other = {view() { throw Error('unreadable'); }, name() { return ''; }, bounds() { return {}; }};
            const app = {mainWindows() { return [other, mailbox]; }, windows() { throw Error('Unneeded inventory'); }};
            const mail = {kind: 'mainWindow', view: 'mail view', title: mailbox.name(), bounds: mailbox.bounds()};
            const state = {version: 1, windows: [mail, {...mail, title: 'Missing'}]};
            const result = resume(app, state, 'planned-restore');
            """)
        XCTAssertEqual(js.evaluateScript("result.restored")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("result.skipped")?.toInt32(), 1)
    }

    func testBatchFolderNavigationPreservesMostRecentUserSelection() {
        let inbox = ["Work", "Inbox"], drafts = ["Work", "Drafts"], personal = ["Personal", "Drafts"]
        let first = OutlookFolderSelection(current: inbox, target: drafts, previous: nil)
        XCTAssertEqual(OutlookFolderSelection(current: drafts, target: personal, previous: first).prior, inbox)
        let archive = ["Work", "Archive"]
        XCTAssertEqual(OutlookFolderSelection(current: archive, target: personal, previous: first).prior, archive)
    }

    func testVerifiedDraftRetriesAnUnsettledMailboxOnceBeforeOpen() throws {
        for (verified, dispatched, expectedAttempts) in [(true, false, 2), (false, false, 1), (true, true, 1)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let entries: [OutlookEntry] = [["kind": "draftText", "verifiedInDrafts": verified]]
            var attempts = 0
            let skipped = try restoreOutlookDrafts(entries, progressURL: url, hash: "checkpoint") { _, _, _, opened in
                attempts += 1
                if attempts == 1 {
                    opened = dispatched
                    throw OutlookMailboxVerificationUnsettled()
                }
                return LiveWindow(launch: 1000, number: 1)
            } onDraftSkip: { _, error in
                XCTAssertTrue(error is OutlookMailboxVerificationUnsettled)
            }
            XCTAssertEqual(attempts, expectedAttempts)
            XCTAssertEqual(skipped, expectedAttempts == 2 ? 0 : 1)
        }
    }

    func testFailedDurableProgressFlushFailsRestoreAndRetryFlushesExistingReceipt() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let identity = LiveWindow(launch: 1000, number: 1)
        let entries: [OutlookEntry] = [["kind": "draftText"]]
        XCTAssertThrowsError(try restoreOutlookDrafts(entries, progressURL: url, hash: "checkpoint") { _, _, _, _ in
            identity
        } onDraftSkip: { _, _ in XCTFail("Unexpected skip") } flush: { _, _ in throw Failure("Disk sync failed") }) {
            XCTAssertEqual($0.localizedDescription, "Disk sync failed")
        }
        let published = try Data(contentsOf: url)
        var flushCount = 0
        let skipped = try restoreOutlookDrafts(entries, progressURL: url, hash: "checkpoint") { index, _, progress, _ in
            XCTAssertTrue(progress.recognizes(index: index, hash: "checkpoint", window: identity))
            return identity
        } onDraftSkip: { _, _ in XCTFail("Unexpected skip") } flush: { data, file in
            flushCount += 1
            XCTAssertEqual(data, published)
            XCTAssertEqual(try JSONDecoder().decode(OutlookRestoreProgress.self, from: data).windows[0], identity)
            XCTAssertEqual(file, url)
        }
        XCTAssertEqual(flushCount, 1)
        XCTAssertEqual(skipped, 0)
    }

    private let bounds = ["x": 10.0, "y": 20.0, "width": 800.0, "height": 600.0]

    func testCacheRequiresCurrentProcessAndUnchangedWindowsAcrossEnrichment() throws {
        let launch = Date()
        let mail: OutlookEntry = ["title": "Inbox • Work", "bounds": bounds, "kind": "mainWindow", "view": "mail view"]
        let key = try XCTUnwrap(OutlookWindowKey(mail))
        let cache = try XCTUnwrap(OutlookAutomaticCache(pid: 7, launch: launch, initial: ["windows": [mail]], captured: [mail]) { [key] })
        func refresh(_ pid: pid_t = 7, _ date: Date? = nil, before: [OutlookWindowKey?], captured: [OutlookEntry],
                     after: [OutlookWindowKey?]) throws -> [OutlookEntry]? {
            try cache.refreshed(pid: pid, launch: date ?? launch, before: { before }, inspect: { captured }, after: { after })
        }
        XCTAssertEqual(try refresh(before: [key], captured: [mail], after: [key])?.count, 1)
        XCTAssertNil(try refresh(9, before: [key], captured: [mail], after: [key]))
        XCTAssertNil(try refresh(7, launch.addingTimeInterval(1), before: [key], captured: [mail], after: [key]))
        XCTAssertNil(try refresh(before: [key, nil], captured: [mail], after: [key]))
        XCTAssertNil(try refresh(before: [key], captured: [], after: [key]))
        XCTAssertNil(try refresh(before: [key], captured: [mail], after: [key, nil]))
        var moved = mail
        moved["title"] = "Archive • Work"
        XCTAssertNil(try refresh(before: [key], captured: [mail], after: [OutlookWindowKey(moved)]))
    }

    func testUnidentifiedMessageWithUnchangedGeometryRequiresFreshScriptRead() throws {
        let launch = Date()
        var window: OutlookEntry = ["kind": "unresolved", "windowClass": "window", "title": "Proposal", "bounds": bounds]
        let key = try XCTUnwrap(OutlookWindowKey(window))
        var keyReads = 0
        func keys() -> [OutlookWindowKey?] { keyReads += 1; return [key] }
        XCTAssertNil(OutlookAutomaticCache(pid: 7, launch: launch, initial: ["windows": [window]], captured: [], liveKeys: keys))
        var compose = window
        compose["kind"] = "draftText"
        let cache = try XCTUnwrap(OutlookAutomaticCache(pid: 7, launch: launch, initial: ["windows": [window]],
                                                        captured: [compose], liveKeys: keys))
        XCTAssertNil(try cache.refreshed(pid: 7, launch: launch, before: keys, inspect: { [] }, after: keys))
        XCTAssertEqual(keyReads, 2)
        window["kind"] = "message"
        window["id"] = 4
        window["accountID"] = 1
        XCTAssertNil(OutlookAutomaticCache(pid: 7, launch: launch, initial: ["windows": [window]], captured: [window], liveKeys: keys))
        XCTAssertEqual(keyReads, 2)
    }

    func testDraftEnrichmentRejectsAWindowChangedDuringTheTextRead() throws {
        let raw: OutlookEntry = ["kind": "unresolved", "bounds": bounds, "title": "Proposal"]
        let changed: OutlookEntry = ["kind": "unresolved", "bounds": bounds, "title": "Another draft"]
        var view = raw
        let enriched = enrichOutlookDrafts([raw], views: [0], windowKey: { _ in OutlookWindowKey(view) }) { _ in
            view = changed
            return ["subject": "Another draft", "bodyText": "Should remain private to this draft"]
        }
        XCTAssertEqual(enriched[0]["kind"] as? String, "unresolved")
        XCTAssertNil(enriched[0]["bodyText"])
        let duplicates = enrichOutlookDrafts([raw], views: [0, 1], windowKey: { _ in OutlookWindowKey(raw) }) { _ in
            XCTFail("An ambiguous window must not be read")
            return nil
        }
        XCTAssertEqual(duplicates[0]["kind"] as? String, "unresolved")

        // Issue 4: nil live confirmation must NOT fall back to the cached pre-read windowKey.
        let unconfirmed = enrichOutlookDrafts([raw], views: [0], windowKey: { _ in OutlookWindowKey(raw) },
                                            confirmKey: { _ in nil }) { _ in
            ["subject": "Proposal", "bodyText": "Should not pass when live confirmation is nil"]
        }
        XCTAssertEqual(unconfirmed[0]["kind"] as? String, "unresolved")
        XCTAssertNil(unconfirmed[0]["bodyText"])
    }

    func testWindowIndexRejectsAmbiguousNamedAndBoundsOnlyMatches() throws {
        let main: OutlookEntry = ["kind": "mainWindow", "bounds": bounds, "title": "Inbox"]
        let message: OutlookEntry = ["kind": "message", "bounds": bounds]
        let key = try XCTUnwrap(OutlookWindowKey(main))
        XCTAssertEqual(OutlookWindowIndex([main]).match(key), 0)
        XCTAssertEqual(OutlookWindowIndex([message]).match(key), 0)
        XCTAssertNil(OutlookWindowIndex([main, message]).match(key))
        XCTAssertNil(OutlookWindowIndex([main, main]).match(key))
        XCTAssertNil(OutlookWindowIndex([message, message]).match(key))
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
            XCTAssertEqual((error as? RecoveryItemsSkipped)?.count, 1)
        }
        let process = try XCTUnwrap(Office.outlook.running)
        let live = try windows(process).compactMap { composeText(in: $0)?["subject"] }
        XCTAssertEqual(live.filter { $0 == available }.count, 1)
        XCTAssertFalse(live.contains(missing))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testNativeSameSubjectDrafts() async throws {
        guard let subject = ProcessInfo.processInfo.environment["OFFICE_RESUME_DUPLICATE_DRAFT_SUBJECT"],
              subject.hasPrefix("Office Resume disposable ") else {
            throw XCTSkip("Requires two isolated, saved Outlook test drafts")
        }
        let process = try XCTUnwrap(Office.outlook.running)
        func fixtures() throws -> [(view: AXUIElement, fields: [String: String])] {
            try windows(process).compactMap { window in
                guard let title = attribute(window, kAXTitleAttribute) as? String, title.hasPrefix(subject + " • "),
                      let fields = composeText(in: window), fields["subject"] == subject else { return nil }
                return (window, fields)
            }
        }
        let initial = try fixtures()
        let bodies = Set(["Disposable first body", "Disposable second body"])
        func markers(in drafts: [(view: AXUIElement, fields: [String: String])]) -> Set<String> {
            Set(bodies.filter { marker in drafts.contains { $0.fields["bodyText"]?.contains(marker) == true } })
        }
        let addressed = initial.filter { item in ["toTextField", "ccTextField", "bccTextField"].contains {
            !item.fields[$0, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } }.count
        guard initial.count == 2, markers(in: initial) == bodies, addressed == 0 else {
            throw Failure("The test found \(initial.count) readable draft windows, \(markers(in: initial).count) test bodies and \(addressed) addressed drafts.")
        }
        let directory = try officeTemporaryDirectory().appendingPathComponent("duplicate-draft-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let checkpoint = directory.appendingPathComponent("outlook.json")
        let entries = try initial.map { item -> OutlookEntry in
            var entry: OutlookEntry = item.fields
            entry["kind"] = "draftText"
            entry["verifiedInDrafts"] = true
            entry["title"] = attribute(item.view, kAXTitleAttribute) as? String
            entry["accountLabel"] = try accountForDraft(entry)
            return entry
        }
        try persist(JSONSerialization.data(withJSONObject: ["version": 1, "windows": entries]), to: checkpoint)
        let closeObserver = await EditorWindowArrival(process: process)
        for (window, _) in initial {
            let button = try XCTUnwrap(attribute(window, kAXCloseButtonAttribute))
            guard CFGetTypeID(button) == AXUIElementGetTypeID(),
                  AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success else {
                throw Failure("A disposable compose window could not close.")
            }
        }
        let remaining = try await closeObserver.observe(fixtures, until: { $0.isEmpty })
        guard remaining.isEmpty else { throw Failure("A disposable compose window remains open.") }
        for _ in 0..<2 {
            try await restoreOutlookSession(from: checkpoint, onDraftSkip: { index, error in
                XCTFail("Disposable draft \(index + 1): \(error.localizedDescription)")
            })
            let restored = try fixtures()
            XCTAssertEqual(restored.count, 2)
            XCTAssertEqual(markers(in: restored), bodies)
        }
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
        let verify = try validateOutlookBeforeQuit(at: capture)
        try verify()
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
