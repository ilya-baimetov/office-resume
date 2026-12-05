import Foundation
import XCTest
@testable import OfficeResume

final class WordAttachmentTests: XCTestCase {
    private let window = LiveWindow(launch: 123.5, number: 23)

    private func restoredAttempt() throws -> AttachmentAttempt {
        let original = WindowReceipt(path: "/tmp/example.docx", window: window)
        let started = AttachmentAttempt(id: UUID(), target: original)
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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
