import Foundation
import XCTest
@testable import OfficeResume

final class SupportLogTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func workspace() throws -> URL {
        let directory = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func report(_ log: SupportLog, officeVersions: [Office: String] = [:]) async -> SupportReport {
        await log.report(appVersion: "0.4.8", appBuild: "37",
                         macOS: OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 0),
                         officeVersions: officeVersions)
    }

    func testOldEventsAreRemovedFromDiskAndFromThePreview() async throws {
        let directory = try workspace()
        let file = directory.appendingPathComponent("events.json")
        let end = now
        let expired = SupportLog(directory: directory, clock: { end.addingTimeInterval(-SupportLog.retention) })
        await expired.record(.quitOffice, .prepare, .succeeded, app: .outlook)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let timely = SupportLog(directory: directory, clock: { end.addingTimeInterval(-SupportLog.retention + 1) })
        await timely.record(.resumeOffice, .restore, .succeeded, app: .word)

        let current = SupportLog(directory: directory, clock: { end })
        await current.prune()
        let preview = await report(current).text
        let onDisk = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(preview.contains("2027-01-14T08:00:01.000Z · resumeOffice · restore · succeeded · Word"))
        XCTAssertFalse(preview.contains("Outlook"))
        XCTAssertFalse(onDisk.contains("com.microsoft.Outlook"))

        let later = SupportLog(directory: directory, clock: { end.addingTimeInterval(1) })
        await later.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testPrivateErrorTextIsStrippedBeforeStorageAndExport() async throws {
        let directory = try workspace()
        let timestamp = now
        let log = SupportLog(directory: directory, clock: { timestamp })
        let privateText = "private@example.invalid /Users/Private/Contract.docx SECRET-DRAFT"
        let networkError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                   userInfo: [NSLocalizedDescriptionKey: privateText])
        await log.record(.access, .signIn, .failed, error: networkError)
        await log.record(.quitOffice, .prepare, .failed, app: .outlook, error: Failure(privateText))
        await log.record(.monitoring, .finish, .failed, error: NSError(domain: privateText, code: 1234))

        let onDisk = try String(contentsOf: directory.appendingPathComponent("events.json"), encoding: .utf8)
        let submission = await report(log, officeVersions: [.word: "16.101", .outlook: privateText])
        let preview = submission.text
        let encoded = try JSONEncoder().encode(submission)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let events = try XCTUnwrap(payload["events"] as? [[String: Any]])
        XCTAssertEqual(payload["format"] as? Int, 2)
        XCTAssertEqual(events.first?["timestamp"] as? String, "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(events.first?["errorCode"] as? Int, -1001)
        for value in [onDisk, preview, String(decoding: encoded, as: UTF8.self)] {
            XCTAssertFalse(value.contains("private@example.invalid"))
            XCTAssertFalse(value.contains("Contract.docx"))
            XCTAssertFalse(value.contains("SECRET-DRAFT"))
            XCTAssertFalse(value.contains("1234"))
        }
        XCTAssertTrue(preview.contains("Word 16.101"))
        XCTAssertTrue(preview.contains("Outlook unknown"))
        XCTAssertTrue(preview.contains("network · code=-1001"))
        XCTAssertTrue(preview.contains("Outlook · office"))
    }

    func testWindowEnumerationFailurePreservesSystemStatusInDiagnostics() async throws {
        let directory = try workspace()
        let timestamp = now
        let log = SupportLog(directory: directory, clock: { timestamp })
        let failure = WindowEnumerationFailure(status: .cannotComplete)
        await log.record(.resumeOffice, .restore, .failed, app: .word, error: failure)

        let submission = await report(log)
        XCTAssertEqual(submission.events.first?.errorKind, "system")
        XCTAssertEqual(submission.events.first?.errorCode, Int(failure.status.rawValue))
        XCTAssertTrue(submission.text.contains("Word · system · code=\(failure.status.rawValue)"))
    }

    func testDiskHistoryIsBoundedAndOwnerOnly() async throws {
        let directory = try workspace()
        let timestamp = now
        let log = SupportLog(directory: directory, clock: { timestamp })
        for _ in 0...SupportLog.maximumEvents { await log.record(.app, .start, .started) }

        let file = directory.appendingPathComponent("events.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let diskData = try Data(contentsOf: file)
        XCTAssertLessThan(diskData.count, 64 * 1024)
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: diskData) as? [[String: Any]])
        XCTAssertEqual(events.count, SupportLog.maximumEvents)
    }

    func testRecoveryTimingSurvivesRelaunchAndAppearsInPreviewAndSubmission() async throws {
        let directory = try workspace()
        let timestamp = now
        let timing = RecoveryTiming(dispatch: 42, confirmation: 350, layout: 12, retries: 1,
                                    windows: WindowRestoreCounts(opened: 2, recreated: 1, missing: 1, placed: 2, unplaced: 1))
        let log = SupportLog(directory: directory, clock: { timestamp })
        await log.record(.monitoring, .restore, .failed, app: .powerpoint, recovery: timing)
        await log.record(.quitOffice, .close, .succeeded, app: .powerpoint, recovery: timing)
        let reopened = SupportLog(directory: directory, clock: { timestamp })
        let submission = await report(reopened)
        XCTAssertEqual(submission.events.first?.recovery, timing)
        XCTAssertNil(submission.events.last?.recovery)
        XCTAssertTrue(submission.text.contains("dispatch 42ms, confirmation 350ms, layout 12ms, retries 1"))
        XCTAssertTrue(submission.text.contains("windows recreated 1, missing 1, placed 2, unplaced 1"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(submission)) as? [String: Any])
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        let recovery = try XCTUnwrap(events.first?["recovery"] as? [String: Any])
        XCTAssertEqual(recovery["dispatch"] as? Int, 42)
        XCTAssertEqual(recovery["windows"] as? [String: Int],
                       ["opened": 2, "unopened": 0, "recreated": 1, "missing": 1, "placed": 2, "unplaced": 1])
    }

    func testRelaunchLogsTheBuildTransitionExactlyOnce() async throws {
        let directory = try workspace()
        let start = now
        let builds = UpdateBuilds(previous: 42, target: 43)
        let old = SupportLog(directory: directory, clock: { start })
        old.expectRelaunch(builds)
        let receipt = directory.appendingPathComponent("pending-update.json")
        let saved = try Data(contentsOf: receipt)

        let new = SupportLog(directory: directory, clock: { start.addingTimeInterval(2) })
        let firstLaunch = await new.recordRelaunch(runningBuild: 43)
        XCTAssertTrue(firstLaunch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        // An interrupted cleanup must not create a second event on the next launch.
        try saved.write(to: receipt)
        let duplicateLaunch = await new.recordRelaunch(runningBuild: 43)
        XCTAssertFalse(duplicateLaunch)
        let exported = await report(new)
        XCTAssertEqual(exported.events.count, 1)
        XCTAssertEqual(exported.events.first?.updateBuilds, builds)
        XCTAssertTrue(exported.text.contains("update · relaunch · succeeded · build 42 → 43"))
    }

    func testRelaunchIntoThePreviousBuildRecordsFailure() async throws {
        let directory = try workspace()
        let start = now
        let log = SupportLog(directory: directory, clock: { start })
        log.expectRelaunch(UpdateBuilds(previous: 42, target: 43))
        let completed = await log.recordRelaunch(runningBuild: 42)
        XCTAssertFalse(completed)
        let exported = await report(log)
        XCTAssertTrue(exported.text.contains("update · relaunch · failed · build 42 → 43"))
    }
}
