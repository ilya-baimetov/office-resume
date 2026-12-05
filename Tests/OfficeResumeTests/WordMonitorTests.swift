import ApplicationServices
import XCTest
@testable import OfficeResume

final class WordMonitorTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: sandbox)
    }

    func testConcurrentCommandCannotEnterTheWordSession() throws {
        let first = try XCTUnwrap(WordCommandLock(sandbox))
        try withExtendedLifetime(first) {
            XCTAssertNil(try WordCommandLock(sandbox))
        }
    }

    func testMissingAndInvalidStateAreDistinguished() throws {
        XCTAssertNil(try wordMonitorState(sandbox))
        try Data("broken".utf8).write(to: sandbox.appendingPathComponent("state.json"))
        XCTAssertThrowsError(try wordMonitorState(sandbox))
    }

    func testPendingQuitSuppressesRecoveryAfterBoot() async throws {
        try await checkMonitor(state: Data(#"{"pending":true}"#.utf8))
    }

    func testCorruptSessionDoesNotTriggerAutomaticRestore() async throws {
        try await checkMonitor(state: Data("broken".utf8))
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
            "windows": [["file": sandbox.appendingPathComponent("missing.docx").absoluteString]]
        ])
        let history = folder.appendingPathComponent("com.microsoft.Word.json")
        try bytes.write(to: history)
        try await observeOnePass(folder: folder, session: session)
        XCTAssertEqual(try Data(contentsOf: history), bytes, "A later shutdown must still receive the normal grace period.")
    }

    private func checkMonitor(state: Data) async throws {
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
            "windows": [["file": sandbox.appendingPathComponent("missing.docx").absoluteString]]
        ])
        try bytes.write(to: prior)
        try await observeOnePass(folder: folder, session: session)
        XCTAssertEqual(try Data(contentsOf: prior), bytes)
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
        let task = Task { try await watch(folder, wordRoot: session) }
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
