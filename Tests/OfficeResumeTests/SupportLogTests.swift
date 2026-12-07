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

    private func report(_ log: SupportLog, officeVersions: [Office: String] = [:]) async -> String {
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
        let preview = await report(current)
        let onDisk = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(preview.contains("86399s ago · resumeOffice · restore · succeeded · Word"))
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
        let preview = await report(log, officeVersions: [.word: "16.101", .outlook: privateText])
        for value in [onDisk, preview] {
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
}
