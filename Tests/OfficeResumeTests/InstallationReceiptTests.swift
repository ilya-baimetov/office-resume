import Foundation
import XCTest
@testable import OfficeResume

final class InstallationReceiptTests: XCTestCase {
    func testPendingBuildsSurviveRelaunchWithoutCountingAReportedBuildAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("installation.json")
        var first = try InstallationReceipt.read(from: file)
        first.observe(31)
        let download = UUID()
        first.observeDownload(download)
        try first.write(to: file)

        var upgraded = try InstallationReceipt.read(from: file)
        upgraded.observe(32)
        XCTAssertEqual(upgraded.id, first.id)
        XCTAssertEqual(upgraded.pending, [31, 32])
        XCTAssertEqual(upgraded.pendingDownloads, [download])
        upgraded.acknowledge([31, 32])
        upgraded.acknowledgeDownloads([download])
        try upgraded.write(to: file)

        var relaunched = try InstallationReceipt.read(from: file)
        relaunched.observe(32)
        XCTAssertEqual(relaunched.id, first.id)
        XCTAssertTrue(relaunched.pending.isEmpty)
        XCTAssertTrue(relaunched.pendingDownloads.isEmpty)
    }
}
