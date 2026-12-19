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

    func testFailedPreparedRestoreKeepsItsPlanAndCapturesOnTheNextEvent() async throws {
        let root = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let earlier = Date(timeIntervalSinceReferenceDate: 100)
        let launch = earlier.addingTimeInterval(20)
        let file = URL(fileURLWithPath: "/fixture/saved.docx")
        let plan = PlannedHost(generation: UUID(), launch: earlier, pid: 1, windows: [Window(file: file)],
                               recoverWhenOpened: true)
        let otherPlan = PlannedHost(generation: UUID(), launch: earlier, pid: 2, windows: [])
        let prior = History(boot: "before", launch: earlier, windows: plan.windows, running: true)
        try PlannedSession(version: 1, hosts: [Office.word.rawValue: plan, Office.outlook.rawValue: otherPlan]).write(root)
        func decision(_ host: PlannedHost, launch: Date) -> MonitorRecoveryDecision {
            monitorRecoveryDecision(boot: "now", launch: launch, prior: prior, planned: host,
                                    hasInterruptedQuit: false, hasOutstandingDrafts: false, openedForSetup: false,
                                    explicitlyResumed: false)
        }
        XCTAssertEqual(decision(plan, launch: launch), .restorePrepared)
        let coordinator = MonitorRecoveryCoordinator()
        try await coordinator.updatePendingHost(.word, generation: plan.generation, root: root) {
            $0.automaticAttemptedLaunch = launch
        }

        var calls: [String] = []
        do {
            let _: Void = try await coordinator.recover {
                try await retryTransientAsync(delayMilliseconds: 0) { () async throws -> HostOperation<Void> in
                    calls.append("restore item")
                    throw Failure("The fixture editor could not recover its item")
                }
            }
            XCTFail("Both attempts should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fixture editor"))
        }
        let reloaded = try XCTUnwrap(PlannedSession.read(root))
        let retained = try XCTUnwrap(reloaded.hosts[Office.word.rawValue])
        XCTAssertNil(retained.resumedLaunch)
        XCTAssertEqual(retained.windows, plan.windows)
        XCTAssertEqual(reloaded.hosts[Office.outlook.rawValue]?.generation, otherPlan.generation)
        if decision(retained, launch: launch) == .capture { calls.append("capture next event") }
        XCTAssertEqual(calls, ["restore item", "restore item", "capture next event"])
        XCTAssertEqual(decision(retained, launch: launch.addingTimeInterval(1)), .restorePrepared)
    }

    func testRestartOrderingIsIndependentOfAnotherHostsPendingQuit() {
        let earlier = Date(timeIntervalSinceReferenceDate: 100)
        let receipt = earlier.addingTimeInterval(10)
        let file = URL(fileURLWithPath: "/fixture/independent.docx")
        let windows = [Window(file: file)]
        let pending = PlannedHost(generation: UUID(), launch: earlier, pid: 1, windows: windows)
        var completed = pending
        completed.resumedLaunch = receipt
        completed.capturedAt = earlier.addingTimeInterval(5)
        let session = PlannedSession(version: 1, hosts: [Office.word.rawValue: completed, Office.outlook.rawValue: pending],
                                     outstandingOutlook: [pending])
        let stale = History(boot: "old", launch: earlier, windows: windows, running: true)
        let restored = History(boot: "old", launch: receipt, windows: windows, running: true)
        let olderCaptureInSameLaunch = History(boot: "old", launch: receipt, windows: windows, running: true,
                                               capturedAt: earlier)
        func decide(_ app: Office, _ history: History, launch: Date? = nil,
                    interrupted: Bool = false, setupLaunch: Bool = false) -> MonitorRecoveryDecision {
            monitorRecoveryDecision(boot: "new", launch: launch, prior: history, planned: session.hosts[app.rawValue],
                                    hasInterruptedQuit: interrupted,
                                    hasOutstandingDrafts: app == .outlook && session.outstandingOutlook?.isEmpty == false,
                                    openedForSetup: setupLaunch, explicitlyResumed: false)
        }
        XCTAssertEqual(decide(.excel, stale), .restoreMonitored, "An unrelated pending quit never blocks Excel")
        XCTAssertEqual(decide(.word, restored), .restoreMonitored, "A restore receipt for Word only invalidates older launches")
        XCTAssertEqual(decide(.word, stale), .capture, "The older Word snapshot is superseded by its own receipt")
        XCTAssertEqual(decide(.word, olderCaptureInSameLaunch), .capture, "A matching launch cannot revive a pre-quit capture")
        XCTAssertEqual(decide(.outlook, stale), .hold, "Outlook's deliberately closed work remains protected")
        XCTAssertEqual(decide(.excel, stale, launch: receipt, interrupted: true), .capture)
        XCTAssertEqual(decide(.excel, stale, launch: receipt, setupLaunch: true), .capture)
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
            }, openCloud: { cloudOpens.append(contentsOf: $0); pending.formUnion($0) },
            confirm: { _ in
                confirmations += 1
                live.formUnion(pending) // simulate the window notification
                pending.removeAll()
                return live
            }, retry: { retries.append(contentsOf: $0); live.formUnion($0) })
        XCTAssertEqual(localBatches, [[first, second]])
        XCTAssertEqual(cloudOpens, [cloud])
        XCTAssertEqual(retries, [second])
        XCTAssertEqual(confirmations, 2)
        XCTAssertEqual(inventoryReads, 1)
        XCTAssertEqual(restored, expected)
    }

    func testColdEditorWaitsForReadableInventoryBeforeSendingAnyDocumentOpen() async throws {
        for app in [Office.word, .excel, .powerpoint] {
            let existing = URL(fileURLWithPath: "/fixture/existing")
            let missing = URL(fileURLWithPath: "/fixture/missing")
            var calls: [String] = []
            var readable = false
            var open: Set<URL> = [existing]
            let restored = try await replayNamedEditorFiles([existing, missing], inventory: {
                calls.append("inventory")
                guard readable else { throw WindowEnumerationFailure(status: .cannotComplete) }
                return open
            }, waitForInventory: {
                XCTAssertEqual(calls, ["inventory"], app.displayName)
                calls.append("window event")
                readable = true
            }, openLocal: { files in
                XCTAssertEqual(files, [missing])
                calls.append("open")
                open.formUnion(files)
            }, openCloud: { _ in XCTFail("Unexpected cloud open") }, confirm: { requested in
                XCTAssertEqual(requested, [existing, missing])
                calls.append("confirm")
                return open
            }, retry: { _ in XCTFail("No additional document open needed") })
            XCTAssertEqual(restored, [existing, missing])
            XCTAssertEqual(calls, ["inventory", "window event", "inventory", "open", "confirm"])
        }
    }

    func testUnreadableInventoryRetriesOnceAndNeverGuessesWhichDocumentsAreOpen() async throws {
        let file = URL(fileURLWithPath: "/fixture/document")
        for failure in [WindowEnumerationFailure(status: .cannotComplete), WindowEnumerationFailure(status: .apiDisabled)] {
            var inventories = 0
            var waits = 0
            do {
                _ = try await replayNamedEditorFiles([file], inventory: {
                    inventories += 1
                    throw failure
                }, waitForInventory: {
                    waits += 1
                }, openLocal: { _ in XCTFail("An unknown inventory must not dispatch any opens") },
                   openCloud: { _ in XCTFail("Unexpected cloud open") },
                   confirm: { _ in XCTFail("No document opens were dispatched"); return [] },
                   retry: { _ in XCTFail("No document opens were dispatched") })
                XCTFail("The host never exposed its windows")
            } catch let observed as WindowEnumerationFailure {
                XCTAssertEqual(observed.status, failure.status)
            }
            XCTAssertEqual(inventories, failure.mayRecover ? 2 : 1)
            XCTAssertEqual(waits, failure.mayRecover ? 1 : 0)
        }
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
                confirm: { _ in open }, retry: { batch in
                    retries.append(contentsOf: batch)
                    open.insert(recoverable)
                    throw Failure("The original no longer exists")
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
            let cloud = try (1...4).map { try XCTUnwrap(URL(string: "https://example.test/site/OneDrive-\($0)")) }
            var open = Set<URL>()
            var calls: [String] = []
            let restored = try await replayNamedEditorFiles(files + cloud + cloud, inventory: { calls.append("inventory"); return open },
                openLocal: { calls.append("local"); open.formUnion($0) },
                openCloud: { XCTAssertEqual($0, cloud); calls.append("cloud"); open.formUnion($0) },
                confirm: { requested in
                    XCTAssertEqual(requested, Set(files + cloud))
                    calls.append("confirm")
                    return open
                },
                retry: { _ in XCTFail("Every workspace item was confirmed") })
            XCTAssertEqual(restored.count, count + cloud.count)
            XCTAssertEqual(calls, ["inventory", "local", "cloud", "confirm"])
        }
    }

    func testCloudBatchKeepsOneRetryAndDoesNotReopenConfirmedFiles() async throws {
        let available = try XCTUnwrap(URL(string: "https://example.test/available.docx"))
        let later = try XCTUnwrap(URL(string: "https://example.test/later.docx"))
        let missing = try XCTUnwrap(URL(string: "https://example.test/missing.docx"))
        var live: Set<URL> = []
        var retries: [URL] = []
        var stages: [String] = []
        let metrics = RecoveryMetrics()
        let restored = try await replayNamedEditorFiles([available, later, missing], inventory: {
            stages.append("inventory")
            return live
        }, openLocal: { _ in XCTFail("Only cloud files were requested") }, openCloud: {
            XCTAssertEqual($0, [available, later, missing])
            stages.append("dispatch")
            live.insert(available)
            throw Failure("The editor accepted only part of the batch")
        }, confirm: { _ in
            stages.append("confirm")
            return live
        }, retry: {
            retries.append(contentsOf: $0)
            if $0.contains(later) { live.insert(later) }
        }, metrics: metrics)
        XCTAssertEqual(restored, [available, later])
        XCTAssertEqual(retries, [later, missing])
        XCTAssertEqual(stages, ["inventory", "dispatch", "confirm", "confirm"])
        XCTAssertEqual(metrics.snapshot?.retries, 2)
    }

    func testCloudBatchWaitsForWindowArrivalAndReusesTheConfirmedInventory() async throws {
        let files = try (1...4).map { try XCTUnwrap(URL(string: "https://example.test/OneDrive/\($0).pptx")) }
        let arrivals = AsyncStream<Void>.makeStream()
        var batches: [[URL]] = [], confirmedReads = 0, initialReads = 0
        let restored = try await replayNamedEditorFiles(files, inventory: {
            initialReads += 1
            return []
        }, openLocal: { _ in XCTFail("Unexpected local open") }, openCloud: {
            batches.append($0)
            arrivals.continuation.yield()
            arrivals.continuation.finish()
        }, confirm: { requested in
            try await readOnOfficeEvents(arrivals.stream, read: {
                confirmedReads += 1
                // Build 57's first AX inventory could precede the native open.
                return confirmedReads == 1 ? Set(files.prefix(1)) : Set(files)
            }, until: { requested.isSubset(of: $0) })
        }, retry: { _ in XCTFail("The window arrival confirmed the whole batch") })
        XCTAssertEqual(restored, Set(files))
        XCTAssertEqual(batches, [files])
        XCTAssertEqual(initialReads, 1)
        XCTAssertEqual(confirmedReads, 2)
    }

    func testPlacedCloudWindowDoesNotReenterLayoutUnlessTheSavedViewsDiffer() throws {
        let file = try XCTUnwrap(URL(string: "https://example.test/report.docx"))
        let placed = Window(file: file, position: CGPoint(x: 60, y: 80))
        let changed = Window(file: file, position: CGPoint(x: 90, y: 80))
        let other = Window(file: URL(fileURLWithPath: "/fixture/other.docx"))
        XCTAssertEqual(pendingNamedLayout([placed, other], placed: [file: placed]), [other])
        XCTAssertEqual(pendingNamedLayout([changed], placed: [file: placed]), [changed])
        XCTAssertEqual(pendingNamedLayout([placed, changed], placed: [file: placed]), [placed, changed])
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
            try await publishAndQuit(seed, apps: apps, prepared: Set(apps), root: root) { app, entry, root in
                let checkpoint = try XCTUnwrap(PlannedSession.read(root))
                XCTAssertEqual(checkpoint.hosts[app.rawValue]?.generation, entry?.generation)
                await fixture.recordQuit(app)
                reachedQuit.fulfill()
                if let gate = release[app] {
                    for await _ in gate.stream { break }
                }
                if app == .outlook { throw Failure("Fixture declined to quit") }
                return []
            }
        }
        await fulfillment(of: [reachedQuit], timeout: 3)
        release.values.forEach { $0.continuation.finish() }
        let report = try await run.value
        let received = await fixture.quitRequests
        XCTAssertEqual(Set(received), Set(apps))
        XCTAssertEqual(received.count, apps.count)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(try PlannedSession.read(root)?.hosts[Office.outlook.rawValue]?.quitIncomplete, true)
    }
}

private actor HeadlessOffice {
    private(set) var quitRequests: [Office] = []

    func recordQuit(_ app: Office) {
        quitRequests.append(app)
    }
}
