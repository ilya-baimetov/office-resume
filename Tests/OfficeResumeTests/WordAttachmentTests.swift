import Foundation
import XCTest
@testable import OfficeResume

final class WordAttachmentTests: XCTestCase {
    private let window = LiveWindow(launch: 123.5, number: 23)

    private func restoredAttempt() throws -> AttachmentAttempt {
        let original = WindowReceipt(path: "/tmp/example.docx", window: window)
        let started = AttachmentAttempt(id: UUID(), target: original)
        let journal = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: journal) }
        try JSONEncoder().encode(started).write(to: journal, options: .withoutOverwriting)
        let resumed = try JSONDecoder().decode(AttachmentAttempt.self, from: Data(contentsOf: journal))
        XCTAssertEqual(resumed.proofName, started.proofName)
        return resumed
    }

    func testPriorNativeProofPreservesSubsequentEditsWithoutComparingOrReapplying() throws {
        let attempt = try restoredAttempt()
        try attempt.reconcile(window: window, verifyPrior: {}, status: { XCTFail("Existing proof suffices"); return "dirty" },
                              unchangedOriginalNeedsAttachment: { XCTFail("Existing proof suffices"); return false }, verifyCurrent: {
            XCTFail("The user has typed since Word produced a matching proof")
        })
    }

    func testInterruptedBeforeProofChecksCurrentContentsReadOnly() throws {
        let attempt = try restoredAttempt()
        var reads = 0
        try attempt.reconcile(window: window, verifyPrior: { throw Failure("Interrupted") },
                              status: { "dirty" }, unchangedOriginalNeedsAttachment: { XCTFail("Dirty window"); return true },
                              verifyCurrent: { reads += 1 })
        XCTAssertEqual(reads, 1)
        XCTAssertThrowsError(try attempt.reconcile(window: window,
                             verifyPrior: { throw Failure("No proof") }, status: { "dirty" },
                             unchangedOriginalNeedsAttachment: { XCTFail("Dirty window"); return true }, verifyCurrent: { throw Failure("User changed the original") }))
    }

    func testUntouchedCleanOriginalRestartsAnAttemptInterruptedBeforeMutation() throws {
        let attempt = try restoredAttempt()
        let result = try attempt.reconcile(window: window, verifyPrior: { throw Failure("No proof") },
                                           status: { "clean" }, unchangedOriginalNeedsAttachment: { true },
                                           verifyCurrent: { XCTFail("The original is the known clean baseline") })
        XCTAssertEqual(result, .restart)
    }

    func testCleanChangedOriginalAndDirtyOriginalCannotRestart() throws {
        let attempt = try restoredAttempt()
        for status in ["clean", "dirty"] {
            var reads = 0
            XCTAssertThrowsError(try attempt.reconcile(window: window, verifyPrior: { throw Failure("No proof") },
                                 status: { status }, unchangedOriginalNeedsAttachment: {
                                     XCTAssertEqual(status, "clean")
                                     return false
                                 }, verifyCurrent: { reads += 1; throw Failure("Divergent content") }))
            XCTAssertEqual(reads, 1)
        }
    }

    func testAProofCannotBeReusedForAnotherWindowOrProcess() throws {
        let attempt = try restoredAttempt()
        for other in [nil, LiveWindow(launch: window.launch, number: 24),
                      LiveWindow(launch: 124, number: window.number)] {
            XCTAssertThrowsError(try attempt.reconcile(window: other,
                                 verifyPrior: { XCTFail("Incorrect document") }, status: { "clean" },
                                 unchangedOriginalNeedsAttachment: { true }, verifyCurrent: { XCTFail("Incorrect document") }))
        }
    }

    func testMissingOrChangedWindowIdentityCannotCompleteRestore() {
        XCTAssertThrowsError(try requireRestoreIdentity(nil))
        XCTAssertThrowsError(try requireRestoreIdentity(LiveWindow(launch: window.launch, number: 24),
                                                        expected: window))
        XCTAssertEqual(try requireRestoreIdentity(window, expected: window), window)
    }
}

extension WordAttachmentTests {
    func testScratchCleanupRequiresConfirmedClosureAndOriginalBytes() throws {
        let seed = Data("seed".utf8)
        let scratch = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try seed.write(to: scratch)
        let unchanged = { try Data(contentsOf: scratch) == seed }
        XCTAssertThrowsError(try removeUnchangedWordSource(scratch, unchanged: unchanged,
            status: { throw Failure("Cannot inspect") }, closeSource: { XCTFail(); return "closed" }))
        XCTAssertThrowsError(try removeUnchangedWordSource(scratch, unchanged: unchanged,
            status: { "dirty" }, closeSource: { XCTFail(); return "closed" }))
        XCTAssertThrowsError(try removeUnchangedWordSource(scratch, unchanged: unchanged,
            status: { "clean" }, closeSource: { throw Failure("Close failed") }))
        XCTAssertThrowsError(try removeUnchangedWordSource(scratch, unchanged: unchanged,
            status: { "clean" }, closeSource: { "closed" }))
        var status = "clean"
        let changed = Data("changed during close".utf8)
        XCTAssertThrowsError(try removeUnchangedWordSource(scratch, unchanged: unchanged, status: { status }, closeSource: {
            try changed.write(to: scratch)
            status = "closed"
            return "closed"
        }))
        XCTAssertEqual(try Data(contentsOf: scratch), changed)
        try seed.write(to: scratch)
        try removeUnchangedWordSource(scratch, unchanged: unchanged, status: { "closed" }, closeSource: { XCTFail(); return "" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
    }

    func testDistinctOriginalsRespectVolumeCaseAndActualFileIdentity() throws {
        let directory = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appendingPathComponent("Invoice.docx")
        let b = directory.appendingPathComponent("invoice.docx")
        XCTAssertTrue(distinctWordOriginals([a.path, b.path], caseSensitive: { _ in true }))
        XCTAssertFalse(distinctWordOriginals([a.path, b.path], caseSensitive: { _ in false }))
        try Data("fixture".utf8).write(to: a)
        let alias = directory.appendingPathComponent("alias.docx")
        try FileManager.default.linkItem(at: a, to: alias)
        XCTAssertFalse(distinctWordOriginals([a.path, alias.path]))
    }

    func testUntitledOwnershipRequiresCurrentLaunchWindowAndName() {
        let receipt = UntitledRestore(launch: window.launch, window: window, name: "Document2")
        XCTAssertTrue(receipt.owns("Document2", window: window))
        XCTAssertFalse(receipt.owns("Document3", window: window))
        XCTAssertFalse(receipt.owns("Document2", window: LiveWindow(launch: window.launch, number: 24)))
        XCTAssertFalse(receipt.owns("Document2", window: LiveWindow(launch: 321, number: window.number)))
    }

    func testUnidentifiedWindowCannotTriggerUntitledRecreation() {
        let other = LiveWindow(launch: window.launch, number: 24)
        XCTAssertThrowsError(try recordedWordWindowIndex(window, among: [nil, other]))
        XCTAssertEqual(try recordedWordWindowIndex(window, among: [nil, other, window]), 2)
        XCTAssertNil(try recordedWordWindowIndex(window, among: [other]))
    }

    func testCancellationBeforeAttachmentJournalNeverOpensACopy() async throws {
        let folder = try officeTemporaryDirectory()
        do {
            _ = try await attachWordOrRecoverCopy(original: folder, copy: folder,
                journal: folder.appendingPathComponent(UUID().uuidString), attach: { throw CancellationError() },
                openCopy: { XCTFail("Cancellation must precede any fallback mutation") })
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
    }

    func testPartialRecoveryRecordsExhaustionAndContinuesWithLaterDocument() async throws {
        let dir = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("state.json")
        let outcomes = dir.appendingPathComponent("restores/session/outcomes.json")
        let captured = dir.appendingPathComponent("1.docx")
        let bytes = Data("captured work".utf8)
        try bytes.write(to: captured)
        var attempts: [Int] = []
        do {
            try await completeWordRecovery(documents: [(1, "one"), (2, "two")], state: ["pending": true], stateFile: state,
                                           outcomesFile: outcomes, restore: { ordinal in
                attempts.append(ordinal)
                if ordinal == 1 { throw Failure("Temporarily unreadable") }
            }, runningLaunch: { Date(timeIntervalSince1970: 123) })
            XCTFail("A skipped item must report partial recovery")
        } catch let error as RecoveryItemsSkipped { XCTAssertEqual(error.count, 1) }
        XCTAssertEqual(attempts, [1, 1, 2])
        let terminal = try JSONDecoder().decode(WordMonitorState.self, from: Data(contentsOf: state))
        XCTAssertFalse(terminal.pending)
        XCTAssertEqual(terminal.resumedLaunch, 123)
        let items = try JSONDecoder().decode([WordRecoveryOutcome].self, from: Data(contentsOf: outcomes))
        XCTAssertEqual(items.map(\.ordinal), [1, 2])
        XCTAssertEqual(items.map(\.status), [.skipped, .restored])
        XCTAssertEqual(try Data(contentsOf: captured), bytes)
    }

    func testUnconfirmedLaunchLeavesTerminalOutcomeWithoutStaleSuccess() async throws {
        let dir = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("state.json")
        let outcomes = dir.appendingPathComponent("outcomes.json")
        do {
            try await completeWordRecovery(documents: [(1, "one")], state: ["resumedLaunch": 1.0, "pending": true],
                                           stateFile: state, outcomesFile: outcomes, restore: { _ in }, runningLaunch: { nil })
            XCTFail("Missing launch must report partial recovery")
        } catch let error as RecoveryItemsSkipped { XCTAssertEqual(error.count, 1) }
        let terminal = try JSONDecoder().decode(WordMonitorState.self, from: Data(contentsOf: state))
        XCTAssertFalse(terminal.pending)
        XCTAssertNil(terminal.resumedLaunch)
        let items = try JSONDecoder().decode([WordRecoveryOutcome].self, from: Data(contentsOf: outcomes))
        XCTAssertEqual(items.map(\.status), [.skipped])
    }
}
