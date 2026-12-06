import AppKit
import XCTest
@testable import OfficeResume

final class MenuPermissionTests: XCTestCase {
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
}
