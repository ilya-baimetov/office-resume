import AppKit
import XCTest
@testable import OfficeResume

private actor RecordedHosts {
    private(set) var apps: [Office] = []
    func append(_ app: Office) { apps.append(app) }
}

final class PlannedSessionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testPartialSessionKeepsOnlyHostsStillAwaitingResumeOnNextQuit() throws {
        let earlier = PlannedHost(generation: UUID(), launch: Date(), pid: 11, windows: [])
        var restored = earlier
        restored.resumedLaunch = Date()
        let original = PlannedSession(version: 1, hosts: [Office.word.rawValue: restored, Office.outlook.rawValue: earlier])
        try original.write(root)
        let disk = try XCTUnwrap(PlannedSession.read(root))
        XCTAssertEqual(Array(disk.pendingHosts().keys), [Office.outlook.rawValue])
        XCTAssertEqual(disk.hosts[Office.word.rawValue]?.generation, earlier.generation)
    }

    func testOlderEditorInventoryCarriesNamedAndUntitledWorkIntoReplacement() throws {
        let old = PlannedHost(generation: UUID(), launch: Date(timeIntervalSinceReferenceDate: 10), pid: 1, windows: [])
        let staged = PlannedHost(generation: UUID(), launch: Date(timeIntervalSinceReferenceDate: 20), pid: 2, windows: [])
        var replacement = PlannedHost(generation: UUID(), launch: Date(timeIntervalSinceReferenceDate: 30), pid: 3, windows: [])
        replacement.carriedEditorGenerations = [old.generation, staged.generation]
        let olderCopy = UUID()
        let fragment = UUID()
        let resumed = UUID()
        let named = "/fixtures/older.docx"
        let missing = "/fixtures/missing.docx"

        func item(_ id: UUID, name: String, path: String = "", restored: Bool = false) -> [String: Any] {
            var value: [String: Any] = ["id": id.uuidString, "name": name, "path": path, "protected": true, "closed": false]
            if restored {
                value["restored"] = ["pid": replacement.pid, "launch": replacement.launch.timeIntervalSinceReferenceDate]
            }
            return value
        }

        func save(_ host: PlannedHost, _ items: [[String: Any]]) throws -> URL {
            let folder = host.directory(.word, in: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let metadata: [String: Any] = ["version": 1, "app": Office.word.rawValue,
                "instance": ["pid": host.pid, "launch": host.launch.timeIntervalSinceReferenceDate], "items": items]
            try JSONSerialization.data(withJSONObject: metadata).write(to: folder.appendingPathComponent("editor.json"))
            return folder
        }

        let previous = try save(old, [item(UUID(), name: "First", path: named), item(UUID(), name: "Missing", path: missing),
                                     item(olderCopy, name: "Full copy"), item(resumed, name: "Already recovered", restored: true)])
        let interrupted = try save(staged, [item(UUID(), name: "Newer", path: named), item(fragment, name: "Partial copy")])
        let fullName = olderCopy.uuidString + ".docx"
        let fragmentName = fragment.uuidString + "-fragment.docx"
        let bytes = Data("recoverable bytes".utf8)
        try bytes.write(to: previous.appendingPathComponent(fullName))
        try bytes.write(to: interrupted.appendingPathComponent(fragmentName))

        let destination = replacement.directory(.word, in: root)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try carryEditorCheckpoint(.word, from: old, staged: staged, into: replacement, root: root)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: destination.appendingPathComponent("editor.json"))) as? [String: Any])
        let items = try XCTUnwrap(document["items"] as? [[String: Any]])
        XCTAssertEqual(Set(items.compactMap { $0["name"] as? String }), ["Newer", "Missing", "Full copy", "Partial copy"])
        XCTAssertTrue(items.allSatisfy { $0["closed"] as? Bool == true })
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(fullName)), bytes)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(fragmentName)), bytes)
        XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent(fullName)), bytes)
        XCTAssertEqual(try Data(contentsOf: interrupted.appendingPathComponent(fragmentName)), bytes)
        XCTAssertEqual(checkpointForResume(old, replacement).generation, replacement.generation)
        XCTAssertEqual(checkpointForResume(old, staged).generation, old.generation)
    }

    func testRetriedQuitRefreshesOpenNamedViewsAndKeepsAlreadyClosedDocuments() throws {
        let file = root.appendingPathComponent("open.xlsx")
        let closed = root.appendingPathComponent("closed.xlsx")
        let folder = root.appendingPathComponent("capture")
        let first = Window(file: file, position: .zero)
        let moved = Window(file: file, position: CGPoint(x: 40, y: 25))
        var host = PlannedHost(generation: UUID(), launch: Date(), pid: 11,
                               windows: [first, Window(file: closed), Window(file: nil)])
        host.refreshEditorViews([moved, moved, Window(file: folder.appendingPathComponent("private.xlsx"))],
                                captureDirectory: folder)
        XCTAssertEqual(host.windows.compactMap(\.file), [closed, file, file])
        XCTAssertEqual(host.windows.compactMap(\.position), [moved.position!, moved.position!])
        XCTAssertEqual(host.windows.filter { $0.file == nil }.count, 1)
    }

    func testUnknownOrDamagedSessionRemainsAvailableForInspection() throws {
        XCTAssertNil(try PlannedSession.read(root))
        let file = root.appendingPathComponent("current.json")
        for input in ["{", "{\"version\":99,\"hosts\":{}}"] {
            try Data(input.utf8).write(to: file)
            XCTAssertThrowsError(try PlannedSession.read(root))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), input)
        }
    }

    func testNewPlannedQuitRetiresOnlyTheSupersededNamedInventory() async throws {
        let prior = Date(timeIntervalSinceReferenceDate: 180)
        let next = prior.addingTimeInterval(1)
        let file = URL(fileURLWithPath: "/fixtures/report.docx")
        let windows = [Window(file: file)]
        var previous = PlannedHost(generation: UUID(), launch: prior, pid: 11, windows: windows,
                                   resumedLaunch: prior, capturedAt: prior)
        let replacement = PlannedHost(generation: UUID(), launch: next, pid: 12, windows: windows, capturedAt: next)
        func write(_ entry: PlannedHost, path: String) throws -> URL {
            let folder = entry.directory(.word, in: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let metadata = folder.appendingPathComponent("editor.json")
            let json: [String: Any] = ["version": 1, "app": Office.word.rawValue,
                "instance": ["pid": entry.pid, "launch": entry.launch.timeIntervalSinceReferenceDate],
                "items": [["id": UUID().uuidString, "name": "report.docx", "path": path, "protected": true, "closed": true]]]
            try JSONSerialization.data(withJSONObject: json).write(to: metadata)
            return metadata
        }
        let older = try write(previous, path: "")
        let newer = try write(replacement, path: file.path)
        let candidate = PlannedSession(version: 1, hosts: [Office.word.rawValue: replacement])
        try candidate.write(root)
        XCTAssertFalse(retireSupersededEditorInventory(.word, previous: previous, replacement: replacement, root: root))
        _ = try write(previous, path: file.path)
        previous.skippedItems = 1
        XCTAssertFalse(retireSupersededEditorInventory(.word, previous: previous, replacement: replacement, root: root))
        previous.skippedItems = nil
        let unrelated = older.deletingLastPathComponent().appendingPathComponent("keep")
        try Data("Retain".utf8).write(to: unrelated)
        XCTAssertFalse(retireSupersededEditorInventory(.word, previous: previous, replacement: replacement, root: root))
        try FileManager.default.removeItem(at: unrelated)
        let old = PlannedSession(version: 1, hosts: [Office.word.rawValue: previous])
        try old.write(root)
        let report = try await publishAndQuit(candidate, apps: [.word], prepared: [.word], root: root, previous: old) { _, _, root in
            XCTAssertEqual(try PlannedSession.read(root)?.hosts[Office.word.rawValue]?.generation, replacement.generation)
            XCTAssertTrue(FileManager.default.fileExists(atPath: older.path))
            return []
        }
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertTrue(report.warnings.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newer.path))
    }

    func testEmptyQuitPreservesLastCheckpointAndConcurrentCommandIsRejected() async throws {
        let entry = PlannedHost(generation: UUID(), launch: Date(), pid: 11, windows: [])
        try PlannedSession(version: 1, hosts: [Office.outlook.rawValue: entry]).write(root)
        let file = root.appendingPathComponent("current.json")
        let before = try Data(contentsOf: file)
        let status = try await quitPlannedOffice(root: root, apps: [])
        XCTAssertEqual(status, "Office is already closed")
        XCTAssertEqual(try Data(contentsOf: file), before)
        let lock = try XCTUnwrap(WordCommandLock(root))
        defer { withExtendedLifetime(lock) {} }
        do {
            _ = try await resumePlannedOffice(root: root)
            XCTFail("A second command must leave the live Office session alone")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("in progress"))
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testInterruptedCaptureBecomesAvailableOnlyWhenInventoryExists() throws {
        let entry = PlannedHost(generation: UUID(), launch: Date(), pid: 4, windows: [])
        let staged = root.appendingPathComponent(Office.word.rawValue + "-preparing.json")
        try JSONEncoder().encode(entry).write(to: staged)
        XCTAssertFalse(hasPlannedSession(in: root))
        let folder = entry.directory(.word, in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("editor.json"))
        XCTAssertTrue(hasPlannedSession(in: root))
    }

    func testResumeContinuesPastPermissionFailuresAndRetainsBothPendingHosts() async throws {
        let host = PlannedHost(generation: UUID(), launch: Date(), pid: 42, windows: [])
        try PlannedSession(version: 1, hosts: [Office.word.rawValue: host, Office.excel.rawValue: host]).write(root)
        let pointer = root.appendingPathComponent("current.json")
        let before = try Data(contentsOf: pointer)
        let checked = RecordedHosts()
        do {
            _ = try await resumePlannedOffice(root: root) { app in
                await checked.append(app)
                throw Failure(app == .word ? "Unasked" : "Denied")
            }
            XCTFail("The operation should report both failures")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Unasked") && error.localizedDescription.contains("Denied"))
        }
        let checks = await checked.apps
        XCTAssertEqual(checks.count, 2)
        XCTAssertEqual(Set(checks), [.word, .excel])
        XCTAssertEqual(try Data(contentsOf: pointer), before)
    }

    func testFailedHostReceiptIsNeverCarriedIntoTheNextCommit() throws {
        let entry = PlannedHost(generation: UUID(), launch: Date(), pid: 1, windows: [])
        var session = PlannedSession(version: 1, hosts: [Office.word.rawValue: entry, Office.excel.rawValue: entry])
        try session.write(root)
        var failed = session
        failed.hosts[Office.word.rawValue]?.resumedLaunch = Date()
        XCTAssertThrowsError(try session.publish(failed, to: root.appendingPathComponent("missing")))
        var next = session
        next.hosts[Office.excel.rawValue]?.resumedLaunch = Date()
        try session.publish(next, to: root)
        let reread = try XCTUnwrap(PlannedSession.read(root))
        XCTAssertNil(reread.hosts[Office.word.rawValue]?.resumedLaunch)
        XCTAssertNotNil(reread.hosts[Office.excel.rawValue]?.resumedLaunch)
    }

    func testTimeoutRemainsArmedAfterBothOutputStreamsClose() {
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try runSubprocess("/bin/sh", ["-c", "exec 1>&- 2>&-; exec /bin/sleep 4"],
                                               timeout: .milliseconds(200)))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
    }

    func testPublicationFailureQuitsWithoutClosingDocumentsFirstAndPreservesStaging() async throws {
        let host = PlannedHost(generation: UUID(), launch: Date(), pid: 1, windows: [])
        let state = PlannedSession(version: 1, hosts: [Office.word.rawValue: host, Office.excel.rawValue: host])
        let stage = preparingFile(.word, in: root)
        try JSONEncoder().encode(host).write(to: stage)
        // A directory at the destination makes the atomic rename fail, even as a privileged user.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("current.json"), withIntermediateDirectories: false)
        let stopped = RecordedHosts()
        let report = try await publishAndQuit(state, apps: [.word, .excel], prepared: [.word, .excel], root: root) { app, entry, _ in
            XCTAssertNil(entry)
            await stopped.append(app)
            return []
        }
        let calls = await stopped.apps
        XCTAssertEqual(Set(calls), [.word, .excel])
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(report.warnings.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
    }

    func testCloseRejectsACheckpointFromAnotherProcessBeforeReadingDocuments() async throws {
        let process = NSRunningApplication.current
        let app = Office.word
        let checkpoint: [String: Any] = [
            "version": 1, "app": app.rawValue, "items": [], "nativeQuit": true,
            "instance": ["pid": -1, "launch": 10] as [String: Any],
        ]
        let file = root.appendingPathComponent("editor.json")
        let data = try JSONSerialization.data(withJSONObject: checkpoint)
        try data.write(to: file)

        do {
            try await closeEditorDocuments(app, in: root, process: process)
            XCTFail("A different process must not authorize closing current documents.")
        } catch let error as Failure {
            XCTAssertEqual(error.localizedDescription, "Editor relaunched before quit")
        }
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testFailedSaveStillRequestsNormalQuitAndRetriesWithForceOnlyIfNeeded() async throws {
        var requests: [Bool] = []
        let warnings = try await finishPlannedQuit(prepareForExit: { throw Failure("Could not verify draft") }) { force in
            requests.append(force)
            return force
        }
        XCTAssertEqual(requests, [false, true])
        XCTAssertEqual(warnings.count, 2)
        XCTAssertTrue(warnings[0].contains("Could not verify draft"))
        XCTAssertTrue(warnings[1].contains("force quit"))

        requests = []
        let normalWarnings = try await finishPlannedQuit(prepareForExit: {}) { force in
            requests.append(force)
            return true
        }
        XCTAssertEqual(requests, [false])
        XCTAssertTrue(normalWarnings.isEmpty)
    }

    func testHostWithoutPreparedCheckpointStillReceivesQuitAndKeepsOlderRecovery() async throws {
        let earlier = PlannedHost(generation: UUID(), launch: Date(), pid: 1, windows: [])
        let state = PlannedSession(version: 1, hosts: [Office.outlook.rawValue: earlier])
        let apps: [Office] = [.word, .outlook]
        let stopped = RecordedHosts()
        let report = try await publishAndQuit(state, apps: apps, prepared: [], root: root) { app, entry, _ in
            XCTAssertNil(entry)
            await stopped.append(app)
            return []
        }
        let calls = await stopped.apps
        XCTAssertEqual(Set(calls), Set(apps))
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(try PlannedSession.read(root)?.hosts[Office.outlook.rawValue]?.generation, earlier.generation)
    }

    func testPartialRecoveryReceiptKeepsForegroundWorkDeferred() async throws {
        let launch = Date()
        var began = false
        let result = try HostOperation<Int>.foreground {
            began = true
            return 2
        }.map { HostRestoreReceipt(launch: launch, skipped: $0) }

        XCTAssertFalse(began)
        let receipt = try await result.finish()
        XCTAssertTrue(began)
        XCTAssertEqual(receipt.incomplete?.count, 2)
        var entry = PlannedHost(generation: UUID(), launch: launch, pid: 42, windows: [], quitIncomplete: true)
        receipt.record(in: &entry)
        XCTAssertEqual(entry.resumedLaunch, launch)
        XCTAssertEqual(entry.skippedItems, 2)
        XCTAssertNil(entry.quitIncomplete)

        HostRestoreReceipt(launch: launch, skipped: 0).record(in: &entry)
        XCTAssertNil(entry.skippedItems)
    }

    func testBackgroundWorkOverlapsAndForegroundWaitsForCompletions() async throws {
        let apps: [Office] = [.word, .excel, .outlook]
        let background = expectation(description: "All three hosts start background work")
        background.expectedFulfillmentCount = apps.count
        let word = AsyncStream<Void>.makeStream(), excel = AsyncStream<Void>.makeStream()
        let foreground = RecordedHosts()
        let firstForeground = expectation(description: "The first foreground operation starts")
        let allowNext = AsyncStream<Void>.makeStream()
        let command = Task {
            var receipts: [Office] = []
            try await runHostOperations(apps, perform: { app -> HostOperation<Office> in
                background.fulfill()
                if app != .outlook {
                    let stream = app == .word ? word.stream : excel.stream
                    for await _ in stream { break }
                }
                if app == .word { return .finished(app) }
                return .foreground {
                    await foreground.append(app)
                    if app == .excel {
                        firstForeground.fulfill()
                        for await _ in allowNext.stream { break }
                    }
                    return app
                }
            }, beforeForeground: {
                XCTAssertEqual(receipts, [.word])
                let active = await foreground.apps
                XCTAssertTrue(active.isEmpty)
            }) { app, result in
                let value = try result.get()
                XCTAssertEqual(app, value)
                receipts.append(app)
            }
            return receipts
        }
        await fulfillment(of: [background], timeout: 3)
        let early = await foreground.apps
        XCTAssertTrue(early.isEmpty)
        word.continuation.finish()
        excel.continuation.finish()
        await fulfillment(of: [firstForeground], timeout: 3)
        let active = await foreground.apps
        XCTAssertEqual(active, [.excel])
        allowNext.continuation.finish()
        let receipts = try await command.value
        XCTAssertEqual(receipts, [.word, .excel, .outlook])
        let order = await foreground.apps
        XCTAssertEqual(order, [.excel, .outlook])
    }

    func testIndependentHostFailuresRetainCheckpointAndPermitRetry() async throws {
        let apps: [Office] = [.word, .excel, .powerpoint]
        let host = PlannedHost(generation: UUID(), launch: Date(), pid: 1, windows: [])
        let state = PlannedSession(version: 1, hosts: Dictionary(uniqueKeysWithValues: apps.map { ($0.rawValue, host) }))
        let stage = preparingFile(.excel, in: root)
        let other = PlannedHost(generation: UUID(), launch: Date(), pid: 2, windows: [])
        try JSONEncoder().encode(other).write(to: stage)
        let stopped = RecordedHosts()
        let report = try await publishAndQuit(state, apps: apps, prepared: Set(apps), root: root) { app, entry, root in
            let disk = try XCTUnwrap(PlannedSession.read(root))
            XCTAssertEqual(Set(disk.pendingHosts().keys), Set(apps.map(\.rawValue)))
            await stopped.append(app)
            if app == .word { throw Failure("Fixture refused to quit") }
            if app == .excel { XCTAssertNil(entry) }
            return []
        }
        let initial = await stopped.apps
        XCTAssertEqual(initial.count, 3)
        XCTAssertEqual(Set(initial), Set(apps))
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertTrue(report.failures.contains { $0.contains("Fixture refused") })
        XCTAssertEqual(report.warnings.count, 1)
        XCTAssertEqual(try PlannedSession.read(root)?.hosts[Office.word.rawValue]?.quitIncomplete, true)
        XCTAssertEqual(try JSONDecoder().decode(PlannedHost.self, from: Data(contentsOf: stage)).generation, other.generation)
        try JSONEncoder().encode(host).write(to: stage)
        let retry = try await publishAndQuit(state, apps: [.word, .excel], prepared: [.word, .excel], root: root) { app, _, _ in
            await stopped.append(app)
            return []
        }
        XCTAssertTrue(retry.failures.isEmpty)
        XCTAssertTrue(retry.warnings.isEmpty)
        let retried = await stopped.apps.dropFirst(initial.count)
        XCTAssertEqual(retried.count, 2)
        XCTAssertEqual(Set(retried), [.word, .excel])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testResumeSkipsAnAlreadyResumedHostWhoseCheckpointIsGone() async throws {
        let priorLaunch = Date(timeIntervalSinceReferenceDate: 500)
        let resumedWord = PlannedHost(generation: UUID(), launch: priorLaunch, pid: 10, windows: [], resumedLaunch: priorLaunch)
        let pendingExcel = PlannedHost(generation: UUID(), launch: priorLaunch, pid: 11, windows: [], resumedLaunch: nil)
        try PlannedSession(version: 1, hosts: [
            Office.word.rawValue: resumedWord,
            Office.excel.rawValue: pendingExcel
        ]).write(root)
        let checked = RecordedHosts()
        do {
            _ = try await resumePlannedOffice(root: root) { app in
                await checked.append(app)
                throw Failure("Pending host failed")
            }
            XCTFail("Expected pending host authorization failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Pending host failed"))
        }
        let checks = await checked.apps
        XCTAssertEqual(checks, [.excel], "Already-resumed Word has no remaining recovery data")
        let disk = try XCTUnwrap(PlannedSession.read(root))
        XCTAssertEqual(disk.hosts[Office.word.rawValue]?.resumedLaunch, priorLaunch)
        XCTAssertNil(disk.hosts[Office.excel.rawValue]?.resumedLaunch)
    }

    func testResumeCombinesPlannedAndMonitoredCheckpointsAcrossFourApps() async throws {
        let sessions = root.appendingPathComponent("Sessions")
        let monitor = root.appendingPathComponent("Monitor")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: monitor, withIntermediateDirectories: false)

        let earlier = Date(timeIntervalSinceReferenceDate: 100)
        let later = earlier.addingTimeInterval(20)
        let olderPlan = PlannedHost(generation: UUID(), launch: earlier, pid: 1, windows: [], capturedAt: earlier)
        let newerPlan = PlannedHost(generation: UUID(), launch: earlier, pid: 2, windows: [], capturedAt: later)
        try PlannedSession(version: 1, hosts: [
            Office.excel.rawValue: newerPlan,
            Office.powerpoint.rawValue: olderPlan
        ]).write(sessions)

        let window = Window(file: URL(fileURLWithPath: "/fixture/recovery-document"))
        for (app, capture) in [(Office.word, earlier), (.excel, earlier), (.powerpoint, later), (.outlook, later)] {
            let history = History(boot: "fixture", launch: earlier, windows: app == .outlook ? [] : [window], running: false,
                                  outlook: app == .outlook ? Data(#"{"version":1,"windows":[]}"#.utf8) : nil, capturedAt: capture)
            try JSONEncoder().encode(history).write(to: monitoredHistoryFile(app, in: monitor))
        }
        let authorizations = RecordedHosts()
        do {
            _ = try await resumePlannedOffice(root: sessions) { app in
                await authorizations.append(app)
                throw Failure("Headless authorization stop")
            }
            XCTFail("Expected fixture authorization to stop before crossing into Office")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Headless authorization stop"))
        }
        let authorized = await authorizations.apps
        XCTAssertEqual(Set(authorized), Set(Office.allCases))
        XCTAssertEqual(latestRecoverySource(planned: newerPlan, monitored: savedMonitoredHistory(.excel, in: monitor)), .planned)
        XCTAssertEqual(latestRecoverySource(planned: olderPlan, monitored: savedMonitoredHistory(.powerpoint, in: monitor)), .monitored)
        XCTAssertTrue(monitorIsNewerThanPlan(savedMonitoredHistory(.powerpoint, in: monitor), olderPlan, app: .powerpoint, root: sessions))
    }
}
