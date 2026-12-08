import AppKit
import XCTest
@testable import OfficeResume

/// Opt-in acceptance against installed Office apps. Uses named, disposable files and
/// recipient-free Outlook drafts. The fixture owner removes them after this run.
final class LiveRecoveryContinuationTests: XCTestCase {
    private func until(_ description: String, timeout: TimeInterval = 100, _ check: () throws -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if try check() { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw Failure("Timed out waiting for " + description)
    }

    func testAllHostsCaptureNewWorkAfterPartialAutomaticRestore() async throws {
        guard let path = ProcessInfo.processInfo.environment["OFFICE_RESUME_CONTINUATION_FIXTURES"] else {
            throw XCTSkip("Requires disposable Office files and an Outlook draft.")
        }
        let fixture = URL(fileURLWithPath: path, isDirectory: true)
        let token = fixture.lastPathComponent
        guard token.hasPrefix("OfficeResume-B48-"),
              fixture.deletingLastPathComponent().standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        else { throw Failure("Unexpected fixture folder.") }
        let fm = FileManager.default
        let root = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let monitor = root.appendingPathComponent("Monitor", isDirectory: true)
        try fm.createDirectory(at: monitor, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let enc = JSONEncoder(), dec = JSONDecoder()
        let editors: [(Office, String)] = [(.word, "docx"), (.excel, "xlsx"), (.powerpoint, "pptx")]
        func file(_ suffix: String, _ ext: String) -> URL { fixture.appendingPathComponent(token + "-" + suffix + "." + ext) }
        func history(_ app: Office) -> URL { monitor.appendingPathComponent(app.rawValue + ".json") }
        func seed(_ app: Office, windows: [Window], outlook: Data? = nil) throws {
            try enc.encode(History(boot: "fixture-boot", launch: .distantPast, windows: windows,
                                   running: true, outlook: outlook)).write(to: history(app))
        }
        for (app, ext) in editors {
            let good = file("restored", ext)
            XCTAssertTrue(fm.fileExists(atPath: good.path))
            try seed(app, windows: [Window(file: file("unavailable", ext)), Window(file: good)])
        }
        let outlook = try XCTUnwrap(Office.outlook.running)
        func draftEntries(_ data: Data) throws -> [[String: Any]] {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(object["windows"] as? [[String: Any]])
        }
        let capture = try await captureAutomaticOutlook(outlook, file: history(.outlook))
        let draft = try XCTUnwrap(try draftEntries(XCTUnwrap(capture)).first { $0["subject"] as? String == token + "-restored" },
                                  "The native Outlook fixture draft must be visible")
        let checkpoint = try JSONSerialization.data(withJSONObject: ["version": 1, "windows": [
            ["kind": "draftText", "title": "", "subject": ""], draft
        ]])
        try seed(.outlook, windows: [], outlook: checkpoint)
        let log = SupportLog(directory: root.appendingPathComponent("Diagnostics"))
        let task = Task { try await watch(monitor, wordRoot: root.appendingPathComponent("Word"), supportLog: log, replayOutlook: { url in
            try await restoreOutlookSession(from: url, authorizeOnLaunch: true) { index, error in
                if index == 1 { XCTFail("Valid disposable draft could not be restored: " + error.localizedDescription) }
            }
        }) }
        do {
            for (app, ext) in editors {
                try await until(app.displayName + " opening the valid document") {
                    guard let process = app.running else { return false }
                    return try windows(process).contains { editorWindowURL($0) == file("restored", ext) }
                }
            }
            let progressURL = monitor.appendingPathComponent(Office.outlook.rawValue + "-before-restore.json.progress.json")
            try await until("the second Outlook draft receipt") {
                guard let data = try? Data(contentsOf: progressURL) else { return false }
                return try dec.decode(OutlookRestoreProgress.self, from: data).windows[1] != nil
            }
            for (app, ext) in editors {
                _ = try runSubprocess("/usr/bin/open", ["-g", "-b", app.rawValue, file("next", ext).path])
            }
            var mail = URLComponents()
            mail.scheme = "mailto"
            mail.path = ""
            mail.queryItems = [URLQueryItem(name: "subject", value: token + "-next"),
                               URLQueryItem(name: "body", value: token + " next monitoring fixture")]
            _ = try runSubprocess("/usr/bin/open", ["-g", "-b", Office.outlook.rawValue, try XCTUnwrap(mail.url).absoluteString])
            for app in Office.allCases {
                try await until(app.displayName + " recording a new window after failure") {
                    let live = try dec.decode(History.self, from: Data(contentsOf: history(app)))
                    guard live.boot != "fixture-boot" else { return false }
                    if app == .outlook {
                        guard let data = live.outlook else { return false }
                        return try draftEntries(data).contains { $0["subject"] as? String == token + "-next" }
                    }
                    return live.windows.contains { $0.file?.deletingPathExtension().lastPathComponent == token + "-next" }
                }
                XCTAssertTrue(fm.fileExists(atPath: monitor.appendingPathComponent(app.rawValue + "-before-restore.json").path))
                print("Verified partial restore and subsequent capture for " + app.displayName)
            }
            let report = await log.report(appVersion: nil, appBuild: nil, macOS: ProcessInfo.processInfo.operatingSystemVersion, officeVersions: [:])
            for app in Office.allCases {
                XCTAssertTrue(report.events.contains { $0.app?.lowercased() == app.displayName.lowercased() && $0.operation == .monitoring && $0.outcome == .failed })
            }
        } catch {
            task.cancel()
            _ = try? await task.value
            throw error
        }
        task.cancel()
        _ = try? await task.value
    }
}
