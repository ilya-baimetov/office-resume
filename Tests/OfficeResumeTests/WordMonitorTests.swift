import ApplicationServices
import XCTest
@testable import OfficeResume

final class WordMonitorTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: sandbox)
    }

    func testEditorsKeepLocalAndCloudDocumentIdentities() {
        XCTAssertEqual(editorDocumentURL("/tmp/Presentation.pptx")?.path, "/tmp/Presentation.pptx")
        let cloud = "https://example.test/Personal/Shared%20Deck.pptx"
        let original = editorDocumentURL(cloud)
        XCTAssertEqual(original?.absoluteString, cloud)
        XCTAssertEqual(original.flatMap { editorOpenURL($0, app: .powerpoint) }?.absoluteString,
                       "ms-powerpoint:ofe%7Cu%7C" + cloud)
        XCTAssertEqual(original.flatMap { editorOpenURL($0, app: .word) }?.absoluteString,
                       "ms-word:ofe%7Cu%7C" + cloud)
        XCTAssertNil(editorDocumentURL("https://me:password@example.test/deck.pptx"))
        XCTAssertNil(editorDocumentURL("file://another-host/deck.pptx"))
        XCTAssertNil(editorDocumentURL("Presentation1"))
    }

    @MainActor
    func testWindowSignalsCoalesceWithoutScanningOtherEditors() async {
        let events = MonitorEvents(center: NotificationCenter(), runningApplication: { _ in nil })
        defer { events.stop() }
        var wakes = events.stream.makeAsyncIterator()
        _ = await wakes.next()
        XCTAssertEqual(events.takePending(), [.word, .excel, .powerpoint, .outlook])

        events.signal([.word])
        events.signal([.word, .excel])
        events.signal([.outlook])
        _ = await wakes.next()
        XCTAssertEqual(events.takePending(), [.word, .excel, .outlook])
        XCTAssertTrue(events.takePending().isEmpty)
    }

    @MainActor
    func testWindowOpeningWakesCaptureBeforeDelayedLayoutFlush() async throws {
        let events = MonitorEvents(center: NotificationCenter(), runningApplication: { _ in nil })
        defer { events.stop() }
        var wakes = events.stream.makeAsyncIterator()
        _ = await wakes.next()
        _ = events.takePending()
        let layout = events.notificationHandler(for: .word)
        let opening = events.notificationHandler(for: .powerpoint)
        let callback = HostWindowNotifications.callback
        var observer: AXObserver?
        XCTAssertEqual(AXObserverCreate(getpid(), callback, &observer), .success)
        let source = try XCTUnwrap(observer)
        let element = AXUIElementCreateApplication(getpid())
        let opened = expectation(description: "Window opening wakes the monitor immediately")
        withExtendedLifetime((layout, opening)) {
            callback(source, element, kAXMovedNotification as CFString, Unmanaged.passUnretained(layout).toOpaque())
            XCTAssertTrue(events.hasPendingLayoutFlush)
            callback(source, element, kAXWindowCreatedNotification as CFString, Unmanaged.passUnretained(opening).toOpaque())
            XCTAssertFalse(events.hasPendingLayoutFlush, "The window-created callback must bypass the pending delay")
        }
        let reader = Task {
            _ = await wakes.next()
            XCTAssertEqual(events.takePending(), [.word, .powerpoint])
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
        reader.cancel()
    }

    func testFailedOutlookInspectionLeavesNewWindowObserved() async {
        let window = AXUIElementCreateApplication(getpid())
        var observed: [AXUIElement] = []
        do {
            _ = try await captureMonitoredOutlook(windows: [window], openedForSetup: false) {
                observed = $0
            } capture: {
                XCTAssertEqual(observed, [window])
                throw Failure("Outlook inventory failed")
            }
            XCTFail("The failed inventory should retain the previous checkpoint")
        } catch {
            XCTAssertEqual(observed, [window])
        }
    }

    func testReplayRecordsOriginalRecipientWhenLaunchServicesOmitsIt() {
        let prior = History(boot: "earlier", launch: Date.distantPast, windows: [], running: true)
        let launch = Date(timeIntervalSinceReferenceDate: 42)
        for exited in [false, true] {
            let resumed = prior.recordingReplay(boot: "now", originalLaunch: launch, originalExited: exited) {
                XCTFail("An existing restore recipient must retain its own receipt")
                return nil
            }
            XCTAssertEqual(resumed.launch, launch)
            XCTAssertEqual(resumed.running, !exited)
        }
    }

    func testBootReplayLooksUpTheNewlyLaunchedRecipient() {
        let prior = History(boot: "earlier", launch: Date.distantPast, windows: [], running: true)
        let launch = Date(timeIntervalSinceReferenceDate: 42)
        let resumed = prior.recordingReplay(boot: "now", originalLaunch: nil, originalExited: false) { launch }
        XCTAssertEqual(resumed.launch, launch)
        XCTAssertTrue(resumed.running)
        let suspended = prior.recordingReplay(boot: "now", originalLaunch: nil, originalExited: false) { nil }
        XCTAssertEqual(suspended.boot, "now")
        XCTAssertEqual(suspended.launch, prior.launch)
        XCTAssertFalse(suspended.running)
    }

    func testInterruptedEditorReadKeepsConfirmedAdditionsAndPriorWindows() {
        let old = Window(file: URL(fileURLWithPath: "/fixture/prior.pptx"))
        let added = Window(file: URL(fileURLWithPath: "/fixture/new.pptx"))
        let partial = EditorWindowCapture(windows: [added], incomplete: true)
        XCTAssertEqual(partial.reconciling(with: [old, added, added]).map(\.file), [added.file, old.file, added.file])
        let complete = EditorWindowCapture(windows: [added], incomplete: false)
        XCTAssertEqual(complete.reconciling(with: [old]).map(\.file), [added.file])
    }

    func testConcurrentCommandCannotEnterTheWordSession() throws {
        let first = try XCTUnwrap(WordCommandLock(sandbox))
        try withExtendedLifetime(first) {
            XCTAssertNil(try WordCommandLock(sandbox))
        }
    }

    func testPermissionOnlyLaunchSurvivesMonitorRestartWithoutConsumingFiles() throws {
        let date = Date(timeIntervalSinceReferenceDate: 171)
        let earlier = date.addingTimeInterval(-1)
        let file = URL(fileURLWithPath: "/fixture/checkpoint.docx")
        let old = History(boot: "mac", launch: earlier, windows: [Window(file: file)], running: true)
        XCTAssertTrue(old.openedForSetup(launch: date, observedSetupLaunch: date))
        let path = sandbox.appendingPathComponent("history.json")
        try JSONEncoder().encode(old.holdingSetupLaunch(boot: "mac", launch: date)).write(to: path)
        let reread = try JSONDecoder().decode(History.self, from: Data(contentsOf: path))
        XCTAssertTrue(reread.openedForSetup(launch: date, observedSetupLaunch: nil))
        XCTAssertEqual(reread.windows.first?.file, file)
        XCTAssertFalse(reread.running)
        XCTAssertFalse(reread.openedForSetup(launch: date.addingTimeInterval(1), observedSetupLaunch: nil))
    }

    func testMissingAndInvalidStateAreDistinguished() throws {
        XCTAssertNil(try wordMonitorState(sandbox))
        try Data("broken".utf8).write(to: sandbox.appendingPathComponent("state.json"))
        XCTAssertThrowsError(try wordMonitorState(sandbox))
    }

    func testPendingQuitSuppressesRecoveryAfterBoot() async throws {
        try await checkMonitor(state: Data(#"{"pending":true}"#.utf8))
    }

    func testPlannedSessionSuppressesEditorRelaunchAfterBoot() async throws {
        let sessions = sandbox.appendingPathComponent("Sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
        let host = PlannedHost(generation: UUID(), launch: Date(), pid: 22, windows: [])
        try PlannedSession(version: 1, hosts: [Office.word.rawValue: host]).write(sessions)
        try await checkMonitor(state: Data(#"{"pending":false}"#.utf8))
    }

    func testPartialResumeSuppressesPriorBootReplayOfReceiptedEditor() async throws {
        try await checkReceiptedEditor(pendingOutlook: true)
    }

    func testOutstandingOutlookWorkSuppressesPriorBootReplayOfReceiptedEditor() async throws {
        try await checkReceiptedEditor(outstandingOutlook: true)
    }

    func testLegacyPendingWordSurvivesCompletedModernReceipt() async throws {
        try await checkReceiptedEditor(pendingLegacyWord: true)
    }

    private func checkReceiptedEditor(pendingOutlook: Bool = false, outstandingOutlook: Bool = false,
                                      pendingLegacyWord: Bool = false) async throws {
        let generation = UUID()
        let priorLaunch = Date(timeIntervalSinceReferenceDate: 23)
        let restored = PlannedHost(generation: generation, launch: priorLaunch, pid: 22,
                                   windows: [], resumedLaunch: priorLaunch)
        let pending = PlannedHost(generation: generation, launch: priorLaunch, pid: 24, windows: [])
        let sessions = sandbox.appendingPathComponent("Sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
        let hosts = [Office.word.rawValue: restored, Office.outlook.rawValue: pendingOutlook ? pending : restored]
        try PlannedSession(version: 1, hosts: hosts, outstandingOutlook: outstandingOutlook ? [pending] : nil).write(sessions)
        let state = try JSONSerialization.data(withJSONObject: ["pending": pendingLegacyWord])
        try await checkMonitor(state: state, expectOriginalHistory: pendingLegacyWord)
    }

    func testCorruptSessionDoesNotTriggerAutomaticRestore() async throws {
        try await checkMonitor(state: Data("broken".utf8))
    }

    func testDamagedMonitorCheckpointsArePreservedBeforeAConfirmedRebuild() throws {
        let launch = Date(timeIntervalSinceReferenceDate: 42)
        let editor = History(boot: "test-boot", launch: launch,
                             windows: [Window(file: URL(fileURLWithPath: "/fixture/confirmed.docx"))], running: true)
        let mail = History(boot: "test-boot", launch: launch, windows: [], running: true,
                           outlook: Data(#"{"version":1,"windows":[{"kind":"mainWindow"}]}"#.utf8))
        let brokenMail = History(boot: "test-boot", launch: launch, windows: [], running: true, outlook: Data("bad".utf8))
        let encoder = JSONEncoder()
        for (app, broken, recovered) in [
            (Office.word, Data("damaged JSON".utf8), editor),
            (.outlook, try encoder.encode(brokenMail), mail)
        ] {
            let file = monitoredHistoryFile(app, in: sandbox)
            try broken.write(to: file)
            let pending = try MonitoredCheckpoint(app, in: sandbox)
            XCTAssertTrue(pending.damaged)
            XCTAssertNil(pending.history)
            XCTAssertNil(savedMonitoredHistory(app, in: sandbox))

            let replacement = try encoder.encode(recovered)
            try pending.publish(replacement, confirmed: false)
            XCTAssertEqual(try Data(contentsOf: file), broken)
            func backups() throws -> [URL] {
                try FileManager.default.contentsOfDirectory(at: sandbox, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(app.rawValue + ".damaged-") }
            }
            XCTAssertTrue(try backups().isEmpty)

            try pending.publish(replacement, confirmed: true)
            let backup = try XCTUnwrap(backups().first)
            XCTAssertEqual(try Data(contentsOf: backup), broken)
            let rebuilt = try MonitoredCheckpoint(app, in: sandbox)
            XCTAssertFalse(rebuilt.damaged)
            XCTAssertTrue(try XCTUnwrap(rebuilt.history).hasRecovery)

            try broken.write(to: file)
            try MonitoredCheckpoint(app, in: sandbox).publish(replacement, confirmed: true)
            XCTAssertEqual(try backups(), [backup], "Retrying preservation reuses the verified copy")
        }
    }

    func testConfirmedCaptureCannotReplaceADifferentDamagedCheckpoint() throws {
        let file = monitoredHistoryFile(.excel, in: sandbox)
        try Data("first corrupt checkpoint".utf8).write(to: file)
        let checkpoint = try MonitoredCheckpoint(.excel, in: sandbox)
        let newer = Data("new corrupt checkpoint".utf8)
        try newer.write(to: file)
        XCTAssertThrowsError(try checkpoint.publish(Data(), confirmed: true))
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }

    func testArchiveRetirementRequiresNewerCaptureAndCoverageOfAllNamedViews() throws {
        let now = Date(timeIntervalSinceReferenceDate: 900)
        let app = Office.word
        let covered = Window(file: URL(fileURLWithPath: "/fixtures/current.docx"))
        let missing = Window(file: URL(fileURLWithPath: "/fixtures/missing.docx"))
        func archive(_ windows: [Window], date: Date, name: String? = nil) throws -> URL {
            let url = sandbox.appendingPathComponent(name ?? "\(app.rawValue)-partial-\(UUID()).json")
            let snapshot = Snapshot(version: 1, captured: date, apps: [app.rawValue: windows], failures: [:])
            try JSONEncoder().encode(snapshot).write(to: url)
            return url
        }
        let old = now.addingTimeInterval(-1)
        let retired = try archive([covered], date: old)
        let before = try archive([covered], date: old, name: app.rawValue + "-before-restore.json")
        let retained = try [
            archive([covered, covered], date: old), archive([covered, missing], date: old),
            archive([covered, Window()], date: old), archive([covered], date: now),
            archive([covered], date: old, name: app.rawValue + ".damaged-unknown.json")
        ]
        let link = sandbox.appendingPathComponent("\(app.rawValue)-partial-\(UUID()).json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: retired)
        let coverage = namedWindowCoverage([covered])
        XCTAssertEqual(Set(supersededMonitorArchives(for: app, in: sandbox, capturedAt: now, coverage: coverage)),
                       [retired, before])
        XCTAssertTrue(supersededMonitorArchives(for: .outlook, in: sandbox, capturedAt: now, coverage: coverage).isEmpty)
        XCTAssertTrue(retained.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testFirstAutomaticRestoreExcludesTheFirstPlannedQuit() async throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "Running the native monitor requires Accessibility.")
        let folder = sandbox.appendingPathComponent("Monitor")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sessions = sandbox.appendingPathComponent("Sessions")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions.path))
        let expected = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(UUID().uuidString + ".docx").absoluteString
        try JSONSerialization.data(withJSONObject: [
            "boot": "previous-boot", "launch": 0, "running": true, "windows": [["file": expected]]
        ]).write(to: folder.appendingPathComponent(Office.word.rawValue + ".json"))
        var restored = false
        let task = Task {
            try await watch(folder, wordRoot: sandbox.appendingPathComponent("Word")) { snapshot in
                XCTAssertEqual(Array(snapshot.apps.keys), [Office.word.rawValue])
                XCTAssertEqual(snapshot.apps[Office.word.rawValue]?.first?.file?.absoluteString, expected)
                XCTAssertNil(try WordCommandLock(sessions), "A concurrent Quit must wait for this restore.")
                restored = true
            }
        }
        for _ in 0..<100 where !restored { try await Task.sleep(nanoseconds: 50_000_000) }
        task.cancel()
        do { try await task.value } catch is CancellationError { }
        XCTAssertTrue(restored)
    }

    func testLaterShutdownOfResumedProcessRetainsWindowHistory() async throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "Running the native monitor requires Accessibility.")
        guard let process = Office.word.running else { throw XCTSkip("This native test needs Word running.") }
        let launch = try XCTUnwrap(process.launchDate)
        try XCTSkipUnless(try windows(process).allSatisfy { documentURL($0) == nil },
                          "Run when Word has no local document windows.")
        let folder = sandbox.appendingPathComponent("Monitor")
        let session = sandbox.appendingPathComponent("Word")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try JSONSerialization.data(withJSONObject: [
            "pending": false, "resumedLaunch": launch.timeIntervalSince1970
        ]).write(to: session.appendingPathComponent("state.json"))
        let query = Process()
        let pipe = Pipe()
        query.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
        query.arguments = ["-n", "kern.bootsessionuuid"]
        query.standardOutput = pipe
        try query.run()
        let boot = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        query.waitUntilExit()
        XCTAssertEqual(query.terminationStatus, 0)
        let bytes = try JSONSerialization.data(withJSONObject: [
            "boot": boot, "launch": launch.timeIntervalSinceReferenceDate, "running": true,
            "windows": [["file": FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(UUID().uuidString + ".docx").absoluteString]]
        ])
        let history = folder.appendingPathComponent("com.microsoft.Word.json")
        try bytes.write(to: history)
        try await observeOnePass(folder: folder, session: session)
        XCTAssertEqual(try Data(contentsOf: history), bytes, "A later shutdown must still receive the normal grace period.")
    }

    private func checkMonitor(state: Data, expectOriginalHistory: Bool = true) async throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "Running the native monitor requires Accessibility.")
        let folder = sandbox.appendingPathComponent("Monitor")
        let session = sandbox.appendingPathComponent("Word")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
        try state.write(to: session.appendingPathComponent("state.json"))
        let prior = folder.appendingPathComponent("com.microsoft.Word.json")
        // A valid previous-boot history triggers restoration without the planned-quit guard.
        // The synthetic target never exists, even if the guard regresses.
        let bytes = try JSONSerialization.data(withJSONObject: [
            "boot": "previous-boot", "launch": 0, "running": true,
            "windows": [["file": FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(UUID().uuidString + ".docx").absoluteString]]
        ])
        try bytes.write(to: prior)
        try await observeOnePass(folder: folder, session: session)
        if expectOriginalHistory { XCTAssertEqual(try Data(contentsOf: prior), bytes) }
        let backup = folder.appendingPathComponent("com.microsoft.Word-before-restore.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    private func observeOnePass(folder: URL, session: URL) async throws {
        // An empty PowerPoint history is updated whether the app is open or closed.
        // This witnesses a monitor pass without requiring the test to launch any app.
        let completed = folder.appendingPathComponent("com.microsoft.Powerpoint.json")
        let sentinel = try JSONSerialization.data(withJSONObject: [
            "boot": "previous-boot", "launch": 0, "windows": [], "running": true
        ])
        try sentinel.write(to: completed, options: .atomic)
        let task = Task {
            try await watch(folder, wordRoot: session) { _ in
                XCTFail("Automatic replay ran during this suppression check")
            }
        }
        var observed = false
        for _ in 0..<120 {
            if let data = try? Data(contentsOf: completed), data != sentinel {
                observed = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        task.cancel()
        do { try await task.value } catch is CancellationError { }
        XCTAssertTrue(observed, "The monitor must process a later app before the suppression assertion counts.")
    }
}
