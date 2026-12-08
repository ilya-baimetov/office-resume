import XCTest
@testable import OfficeResume

final class RecoveryHarnessTests: XCTestCase {
    func testSlowOutlookRecoveryDoesNotBlockTheEditorMonitorLanes() async throws {
        let inbox = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let finishOutlook = AsyncStream<Void>.makeStream()
        let outlookStarted = expectation(description: "Outlook is recovering")
        let editorsFinished = expectation(description: "The three editors finish while Outlook is blocked")
        editorsFinished.expectedFulfillmentCount = 3
        let coordinator = MonitorRecoveryCoordinator()
        let monitor = Task {
            try await runMonitorLanes(inbox.stream, takePending: { Set(Office.allCases) }) { app, signals in
                for await _ in signals {
                    try await coordinator.recover { () async throws -> HostOperation<Void> in
                        if app == .outlook {
                            outlookStarted.fulfill()
                            for await _ in finishOutlook.stream { break }
                        }
                        return .finished(())
                    }
                    if app != .outlook { editorsFinished.fulfill() }
                }
            }
        }
        inbox.continuation.yield()
        await fulfillment(of: [outlookStarted, editorsFinished], timeout: 3)
        finishOutlook.continuation.finish()
        inbox.continuation.finish()
        try await monitor.value
    }

    func testPreparedCheckpointIsEligibleOnlyForANewUserLaunch() {
        let first = Date(timeIntervalSinceReferenceDate: 100)
        let later = first.addingTimeInterval(1)
        var host = PlannedHost(generation: UUID(), launch: first, pid: 1, windows: [], recoverWhenOpened: true)
        XCTAssertFalse(shouldRecoverPreparedHost(host, launch: first, openedForSetup: false))
        XCTAssertFalse(shouldRecoverPreparedHost(host, launch: later, openedForSetup: true))
        XCTAssertTrue(shouldRecoverPreparedHost(host, launch: later, openedForSetup: false))
        host.quitIncomplete = true
        XCTAssertFalse(shouldRecoverPreparedHost(host, launch: later, openedForSetup: false))
        host.quitIncomplete = nil
        host.resumedLaunch = later
        XCTAssertFalse(shouldRecoverPreparedHost(host, launch: later, openedForSetup: false))
    }

    func testSharedReplayBatchesLocalFilesAndRetriesOnlyUnconfirmedFiles() async throws {
        let existing = URL(fileURLWithPath: "/fixture/existing.docx")
        let first = URL(fileURLWithPath: "/fixture/a.docx")
        let second = URL(fileURLWithPath: "/fixture/b.docx")
        let cloud = try XCTUnwrap(URL(string: "https://example.test/site/report.docx"))
        let expected = Set([existing, first, second, cloud])
        var live = Set([existing]), pending: Set<URL> = []
        var localBatches: [[URL]] = [], cloudOpens: [URL] = [], retries: [URL] = [], confirmations = 0
        var inventoryReads = 0
        let restored = try await replayNamedEditorFiles([existing, first, second, first, cloud], inventory: {
            inventoryReads += 1
            return live
        },
            openLocal: { batch in
                localBatches.append(batch)
                pending.insert(first)
                throw Failure("The host accepted just the first file")
            }, openCloud: { cloudOpens.append($0); pending.insert($0) },
            confirm: { _ in
                confirmations += 1
                live.formUnion(pending) // simulate the window notification
                pending.removeAll()
                return live
            }, retry: { retries.append($0); live.insert($0) })
        XCTAssertEqual(localBatches, [[first, second]])
        XCTAssertEqual(cloudOpens, [cloud])
        XCTAssertEqual(retries, [second])
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(inventoryReads, 2)
        XCTAssertEqual(restored, expected)
    }

    func testImmediateQuitPreservesConfirmedFilesWhenEachEditorExitsMidRead() throws {
        for app in [Office.word, .excel, .powerpoint] {
            let prior = Window(file: URL(fileURLWithPath: "/fixture/previous"))
            let immediate = Window(file: URL(fileURLWithPath: "/fixture/opened-just-before-quit"))
            let interrupted = resolveEditorWindows(app, observations: [(immediate, nil), (Window(), "OneDrive")],
                                                   documents: nil)
            XCTAssertTrue(interrupted.incomplete)
            XCTAssertEqual(interrupted.reconciling(with: [prior]), [immediate, prior])
        }
    }

    func testFailedReplayRetriesOnceAndAllowsANewCaptureForEveryEditor() async throws {
        for app in [Office.word, .excel, .powerpoint] {
            let unavailable = URL(fileURLWithPath: "/fixture/a")
            let recoverable = URL(fileURLWithPath: "/fixture/z")
            let new = URL(fileURLWithPath: "/fixture/new")
            var open = Set<URL>()
            var retries: [URL] = []
            let recovered = try await replayNamedEditorFiles([unavailable, recoverable], inventory: { open },
                openLocal: { _ in throw Failure("No documents opened in the first attempt") },
                openCloud: { _ in XCTFail("Only local fixture files were requested") },
                confirm: { _ in open }, retry: { file in
                    retries.append(file)
                    if file == unavailable { throw Failure("The original no longer exists") }
                    open.insert(file)
                })
            XCTAssertEqual(recovered, [recoverable])
            XCTAssertEqual(retries, [unavailable, recoverable])
            let capture = resolveEditorWindows(app, observations: [(Window(file: new), nil)], documents: [])
            XCTAssertEqual(capture.reconciling(with: recovered.map { Window(file: $0) }), [Window(file: new)])
        }
    }

    func testSmallAndLargeRestoreUseTheSameNumberOfCalls() async throws {
        for count in [3, 50] {
            let files = (0..<count).map { URL(fileURLWithPath: "/fixture/local-\($0)") }
            let cloud = try XCTUnwrap(URL(string: "https://example.test/site/OneDrive"))
            var open = Set<URL>()
            var calls: [String] = []
            let restored = try await replayNamedEditorFiles(files + [cloud], inventory: { calls.append("inventory"); return open },
                openLocal: { calls.append("local"); open.formUnion($0) },
                openCloud: { calls.append("cloud"); open.insert($0) },
                confirm: { _ in calls.append("confirm"); return open },
                retry: { _ in XCTFail("Every workspace item was confirmed") })
            XCTAssertEqual(restored.count, count + 1)
            XCTAssertEqual(calls, ["inventory", "local", "cloud", "confirm"])
        }
    }

    func testLayoutReusesOpenConfirmationInventoryForSmallAndLargeRestores() async throws {
        for count in [3, 50] {
            let saved = (0..<count).map { index in
                Window(file: URL(fileURLWithPath: "/fixture/layout-\(index).docx"), position: CGPoint(x: 60, y: 80))
            }
            let paths = saved.compactMap(\.file)
            var opened = Set<URL>()
            var current: [ObservedNamedView<Int>] = []
            var inventoryReads = 0
            var moved = Set<Int>()
            func inventory() -> Set<URL> {
                inventoryReads += 1
                current = paths.enumerated().compactMap { index, file in
                    guard opened.contains(file) else { return nil }
                    return ObservedNamedView(handle: index, frame: Window(file: file, position: .zero))
                }
                return opened
            }
            _ = try await replayNamedEditorFiles(paths, inventory: inventory,
                openLocal: { opened.formUnion($0) }, openCloud: { _ in XCTFail("Only local files were requested") },
                confirm: { _ in inventory() }, retry: { _ in XCTFail("Every file was confirmed") })
            let layout = Dictionary(uniqueKeysWithValues: zip(paths, saved.map { [$0] }))
            try await restoreNamedWindowGroups(layout, initial: current, screens: [], refresh: { _ in
                _ = inventory()
                return current.map(\.handle)
            }, measure: { _ in
                XCTFail("File confirmation already read the frame")
                return Window()
            }, observe: { _, _ in
                XCTFail("Every saved view is already visible")
                return []
            }, add: { _, _, _ in XCTFail("No more views are needed") }, move: { handle, file, frame in
                XCTAssertEqual(file, paths[handle])
                XCTAssertEqual(frame, saved[handle])
                XCTAssertTrue(moved.insert(handle).inserted)
            }, onSkip: { _, error in XCTFail("Unexpected skipped layout: \(error)") })
            XCTAssertEqual(inventoryReads, 2, "One initial read and one open confirmation, independent of the number of files")
            XCTAssertEqual(moved, Set(0..<count))
        }
    }

    func testLayoutRefreshesOnlyAfterCreatingAMissingView() async throws {
        let first = URL(fileURLWithPath: "/fixture/multiple.docx")
        let other = URL(fileURLWithPath: "/fixture/unchanged.docx")
        let primary = ObservedNamedView(handle: 1, frame: Window(file: first, position: .zero))
        let second = ObservedNamedView(handle: 2, frame: Window(file: first, position: CGPoint(x: 80, y: 100)))
        let unchanged = ObservedNamedView(handle: 3, frame: Window(file: other, position: .zero))
        var calls: [String] = []
        try await restoreNamedWindowGroups([first: [primary.frame, second.frame], other: [unchanged.frame]],
            initial: [primary, unchanged], screens: [], refresh: { file in
                XCTAssertEqual(file, first)
                calls.append("refresh")
                return [primary.handle, second.handle]
            }, measure: { handle in
                XCTAssertNotEqual(handle, unchanged.handle)
                calls.append("measure")
                return handle == primary.handle ? primary.frame : second.frame
            }, observe: { _, _ in
                XCTFail("The new view is immediately visible")
                return []
            }, add: { file, source, observed in
                XCTAssertEqual(file, first)
                XCTAssertEqual(source, primary.handle)
                XCTAssertEqual(observed, 1)
                calls.append("create")
            }, move: { _, _, _ in XCTFail("All frames already match") },
            onSkip: { _, error in XCTFail("Unexpected skipped layout: \(error)") })
        XCTAssertEqual(calls, ["create", "refresh", "measure", "measure"])
    }

    func testReuseRequiresMatchingWindowsAndEveryNamedOriginalToBeSaved() {
        let file = URL(fileURLWithPath: "/fixture/a.docx")
        let view = Window(file: file, position: CGPoint(x: 10, y: 20))
        let saved = EditorDocument(name: "a.docx", path: file.path, saved: true)
        let edited = EditorDocument(name: "a.docx", path: file.path, saved: false)
        let untitled = EditorDocument(name: "Untitled", path: "", saved: false)
        XCTAssertEqual(reusableEditorCheckpoint([view], live: [view], documents: [saved]), [view])
        XCTAssertNil(reusableEditorCheckpoint([view], live: [view], documents: [edited]))
        XCTAssertNil(reusableEditorCheckpoint([view], live: [view], documents: [saved, untitled]))
        XCTAssertNil(reusableEditorCheckpoint([view], live: [view, Window()], documents: [saved]))
        XCTAssertNil(reusableEditorCheckpoint([view], live: [Window()], documents: [saved]))
    }

    func testQuitCommitsCheckpointBeforeAllFourAppsReceiveTheirQuitRequests() async throws {
        let root = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let apps = Office.allCases
        let fixture = HeadlessOffice()
        let reachedQuit = expectation(description: "All four hosts reach quit without waiting for another app")
        reachedQuit.expectedFulfillmentCount = apps.count
        let release = Dictionary(uniqueKeysWithValues: apps.map { ($0, AsyncStream<Void>.makeStream()) })
        let launch = Date(timeIntervalSinceReferenceDate: 100)
        let host = PlannedHost(generation: UUID(), launch: launch, pid: 1, windows: [])
        let seed = PlannedSession(version: 1, hosts: Dictionary(uniqueKeysWithValues: apps.map { ($0.rawValue, host) }))

        let run = Task {
            try await publishAndQuit(seed, ready: apps, root: root) { app, entry, root in
                let checkpoint = try XCTUnwrap(PlannedSession.read(root))
                XCTAssertEqual(checkpoint.hosts[app.rawValue]?.generation, entry.generation)
                await fixture.recordQuit(app)
                reachedQuit.fulfill()
                if let gate = release[app] {
                    for await _ in gate.stream { break }
                }
                if app == .outlook { throw Failure("Draft still saving") }
            }
        }
        await fulfillment(of: [reachedQuit], timeout: 3)
        release.values.forEach { $0.continuation.finish() }
        let failures = try await run.value
        let received = await fixture.quitRequests
        XCTAssertEqual(Set(received), Set(apps))
        XCTAssertEqual(received.count, apps.count)
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(try PlannedSession.read(root)?.hosts[Office.outlook.rawValue]?.quitIncomplete, true)
    }
}

private actor HeadlessOffice {
    private(set) var quitRequests: [Office] = []

    func recordQuit(_ app: Office) {
        quitRequests.append(app)
    }
}
