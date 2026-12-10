import AppKit
import XCTest
@testable import OfficeResume

final class MenuPermissionTests: XCTestCase {
    func testRecoveryNoticeShowsUnverifiedWorkAndKeepsLayoutDetailsInDiagnostics() {
        let quit = OfficeRecoveryNotice(kind: .unverifiedQuit, details: "Outlook could not verify its draft.")
        XCTAssertEqual(quit.outcome, .succeeded)
        XCTAssertEqual(quit.presentation?.details, quit.details)

        let layout = OfficeRecoveryNotice(kind: .layoutOnly, details: "One placement was not restored.")
        XCTAssertNil(layout.presentation)
        XCTAssertEqual(layout.localizedDescription, layout.details)

        let restore = OfficeRecoveryNotice(kind: .incompleteRestore, details: "One document is missing.", layoutDetails: layout.details)
        XCTAssertEqual(restore.outcome, .failed)
        XCTAssertEqual(restore.presentation?.details, restore.details)
        XCTAssertTrue(restore.localizedDescription.contains(layout.details))
    }

    @MainActor
    func testAccessibilityRowShowsPermissionAndOpensSettingsInBothStates() throws {
        let controller = OfficeMenuController()
        for (granted, text, color) in [(true, "OK", NSColor.systemGreen), (false, "Fix", NSColor.systemRed)] {
            let row = controller.accessibilityRow(granted: granted)
            let title = try XCTUnwrap(row.attributedTitle)
            XCTAssertEqual(title.string, "Accessibility · " + text)
            XCTAssertEqual(title.attribute(.foregroundColor, at: title.length - 1, effectiveRange: nil) as? NSColor, color)
            XCTAssertEqual(row.accessibilityLabel(), "Accessibility, " + text)
            XCTAssertTrue(row.isEnabled)
            XCTAssertTrue(row.target === controller)
            XCTAssertEqual(row.action, NSSelectorFromString("openAccessibility"))
        }
    }

    @MainActor
    func testAccessRowExposesSeparateActionsAndKeepsSignOutInAccount() throws {
        let controller = OfficeMenuController()
        let row = controller.accessRow(status: .complimentary)
        let stack = try XCTUnwrap(row.view as? NSStackView)
        let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(row.accessibilityLabel(), "Access, Complimentary")
        XCTAssertEqual(buttons.map { $0.accessibilityLabel() }, ["Refresh Access", "Account"])
        XCTAssertEqual(buttons.map(\.action), [NSSelectorFromString("refreshSubscription"), NSSelectorFromString("showAccount")])
        XCTAssertEqual(row.action, NSSelectorFromString("showAccount"))
        XCTAssertGreaterThan(stack.frame.width, 0)

        let signedOut = controller.accessRow(status: .signedOut)
        let signedOutStack = try XCTUnwrap(signedOut.view as? NSStackView)
        XCTAssertEqual(signedOutStack.arrangedSubviews.compactMap { ($0 as? NSButton)?.title }, ["Sign In…"])
    }
}
