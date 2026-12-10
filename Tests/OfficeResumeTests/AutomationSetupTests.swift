import AppKit
import Carbon
import XCTest
@testable import OfficeResume

@MainActor
final class AutomationSetupTests: XCTestCase {
    private let officeURL = URL(fileURLWithPath: "/Applications/Microsoft Word.app")

    func testAppleEventStatusesDistinguishMissingConsentDenialAndClosedTarget() {
        XCTAssertEqual(AutomationAccess(status: noErr), .allowed)
        XCTAssertEqual(AutomationAccess(status: OSStatus(errAEEventWouldRequireUserConsent)), .unasked)
        XCTAssertEqual(AutomationAccess(status: OSStatus(errAEEventNotPermitted)), .denied)
        XCTAssertEqual(AutomationAccess(status: OSStatus(procNotFound)), .closed)
    }

    func testSilentPermissionCheckTimesOutWhileNativeCallIsStillBlocked() async {
        let checks = SilentAutomationChecks(limit: .milliseconds(100))
        let started = expectation(description: "Native check started")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let first = Task {
            await checks.check(41) {
                started.fulfill()
                _ = unblock.wait(timeout: .now() + 3)
                return .allowed
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let samePID = await checks.check(41) {
            XCTFail("A pending permission check must not start another native call")
            return .denied
        }
        let firstResult = await first.value
        XCTAssertEqual(firstResult, SilentAutomationChecks.timeoutResult)
        XCTAssertEqual(samePID, firstResult)
        let otherHost = await checks.check(42) { .allowed }
        XCTAssertEqual(otherHost, .allowed)
        let retry = await checks.check(41) {
            XCTFail("The deadline must not release the still-blocked native check")
            return .denied
        }
        XCTAssertEqual(retry, firstResult)
    }

    func testCommandsPreflightWithoutAskingAndExplainRepairForUnapprovedHosts() async throws {
        for state in [AutomationAccess.allowed, .unasked, .denied] {
            var setup = AutomationSetup()
            setup.pid = { _ in 41 }
            setup.ready = { _, _ in true }
            setup.open = { _ in XCTFail("Quit must never launch a host"); return 0 }
            var probes: [Bool] = []
            setup.probe = { _, ask in probes.append(ask); return state }
            do {
                try await setup.requireForCommand(.excel, capturedPID: 41)
                XCTAssertEqual(state, .allowed)
            } catch {
                XCTAssertNotEqual(state, .allowed)
                XCTAssertTrue(error.localizedDescription.contains("Review permissions after installation"))
                XCTAssertTrue(error.localizedDescription.contains("Excel"))
            }
            XCTAssertEqual(probes, [false])
        }
    }

    func testExplicitResumeWaitsForTheNewHostIdentityBeforeSilentPreflight() async throws {
        var setup = AutomationSetup()
        var launched = false, readyChecks = 0
        var lookups = 0
        setup.installed = { _ in
            lookups += 1
            return lookups == 1 ? self.officeURL : nil
        }
        setup.pid = { _ in launched ? 42 : nil }
        setup.open = { _ in launched = true; return 42 }
        setup.ready = { _, _ in readyChecks += 1; return readyChecks >= 2 }
        setup.awaitLaunch = { pid in XCTAssertEqual(pid, 42) }
        setup.probe = { pid, ask in
            XCTAssertEqual(readyChecks, 2)
            XCTAssertEqual(pid, 42)
            XCTAssertFalse(ask)
            return .allowed
        }
        try await setup.requireForCommand(.word)
        XCTAssertTrue(launched)
        XCTAssertEqual(lookups, 1)
    }

    func testEditorLaunchCanWaitForReadinessWithoutCheckingAutomation() async throws {
        var setup = AutomationSetup()
        var launched = false
        var ready = false
        setup.installed = { _ in self.officeURL }
        setup.pid = { _ in launched ? 42 : nil }
        setup.open = { _ in launched = true; return 42 }
        setup.ready = { _, pid in pid == 42 && ready }
        setup.awaitLaunch = { pid in XCTAssertEqual(pid, 42); ready = true }
        setup.probe = { _, _ in XCTFail("Local-file restore must be able to launch without Automation"); return .denied }

        let pid = try await setup.prepareRunningHost(.word)
        XCTAssertEqual(pid, 42)
        XCTAssertTrue(ready)
    }

    func testStagingOnlyHoldsClosedHostsOnceInventoryExists() throws {
        let root = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let word = root.appendingPathComponent("Word")
        let host = PlannedHost(generation: UUID(), launch: Date(), pid: 41, windows: [])
        try JSONEncoder().encode(host).write(to: preparingFile(.word, in: root))
        XCTAssertTrue(try AutomationSetup.mayOpenHosts(sessions: root, word: word))
        let folder = host.directory(.word, in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("editor.json"))
        XCTAssertFalse(try AutomationSetup.mayOpenHosts(sessions: root, word: word))
    }

    func testOnlyRunningUnaskedTargetReceivesRequestAndOnlyAfterInspection() async {
        for initial in [AutomationAccess.allowed, .unasked, .denied] {
            var probes: [Bool] = []
            var setup = AutomationSetup()
            setup.pid = { _ in 123 }
            setup.probe = { _, ask in probes.append(ask); return ask ? .allowed : initial }
            setup.open = { _ in XCTFail("Already running"); return 0 }
            let observed = await setup.inspect(.word)
            XCTAssertEqual(observed, initial)
            XCTAssertEqual(probes, [false])
            let result = await setup.request(.word, allowLaunch: false) { _, _ in XCTFail("Already running") }
            XCTAssertEqual(result, initial == .unasked ? .allowed : initial)
            XCTAssertEqual(probes, initial == .unasked ? [false, false, true] : [false, false])
        }
    }

    func testMissingClosedAndIntentionallyHeldHostsNeverPromptOrLaunchOnInspection() async {
        var setup = AutomationSetup()
        setup.pid = { _ in nil }
        setup.open = { _ in XCTFail("Host should remain closed"); return 0 }
        setup.probe = { _, _ in XCTFail("No running target"); return .denied }
        for (installed, mayOpen, expected) in [(false, true, AutomationAccess.missing), (true, true, .closed),
                                              (true, false, .held)] {
            setup.installed = { _ in installed ? self.officeURL : nil }
            setup.mayOpen = { mayOpen }
            let state = await setup.inspect(.excel)
            XCTAssertEqual(state, expected)
            let requested = await setup.request(.excel, allowLaunch: expected != .closed) { _, _ in XCTFail("Unexpected launch") }
            XCTAssertEqual(requested, expected)
        }
    }

    func testClosedHostNeedsExplicitLaunchAndANewGrantIsRequestedOnlyOnce() async {
        var setup = AutomationSetup()
        var running: pid_t?
        var launched: [Office] = []
        var probes: [Bool] = []
        setup.pid = { _ in running }
        setup.installed = { _ in self.officeURL }
        setup.mayOpen = { true }
        setup.open = { _ in running = 123; return 123 }
        setup.probe = { pid, ask in
            XCTAssertEqual(pid, 123)
            let allowed = probes.contains(true) || ask
            probes.append(ask)
            return allowed ? .allowed : .unasked
        }
        let declined = await setup.request(.word, allowLaunch: false) { _, _ in XCTFail("Launch without consent") }
        XCTAssertEqual(declined, .closed)
        XCTAssertNil(running)
        for _ in 0..<2 {
            let result = await setup.request(.word, allowLaunch: true) { app, _ in launched.append(app) }
            XCTAssertEqual(result, .allowed)
        }
        XCTAssertEqual(launched, [.word])
        XCTAssertEqual(probes, [false, true, false])
    }
}
