import AppKit
import XCTest
@testable import OfficeResume

final class NamedWindowLayoutTests: XCTestCase {
    private func view(_ x: CGFloat, _ name: String = "/Fixture.xlsx") -> Window {
        Window(file: URL(fileURLWithPath: name), position: CGPoint(x: x, y: 10),
               size: CGSize(width: 600, height: 420), minimized: false)
    }

    func testExistingFramesAreMatchedRegardlessOfEnumerationOrder() throws {
        let assignments = try namedViewAssignments(saved: [view(0), view(800)], live: [view(800), view(0), view(1600)])
        XCTAssertEqual(assignments.map(\.saved), [0, 1])
        XCTAssertEqual(assignments.map(\.live), [1, 0])
    }

    func testMissingFramesAndExtraUnidentifiedViewsRemainPending() {
        XCTAssertThrowsError(try namedViewAssignments(saved: [view(0), view(800)], live: [view(0)]))
        XCTAssertThrowsError(try namedViewAssignments(saved: [view(0)], live: [view(400), view(800)]))
        XCTAssertThrowsError(try namedViewAssignments(saved: [view(0)], live: [view(0, "/Other/Fixture.xlsx")]))
    }

    func testViewCanBePlacedWithoutMovingAnAlreadyMatchedWindow() throws {
        let assignments = try namedViewAssignments(saved: [view(0), view(800)], live: [view(300), view(0)])
        XCTAssertEqual(assignments.map(\.live), [1, 0])
    }

    func testWindowClampingUsesTheActualDockAndMenuBounds() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rightDock = CGRect(x: 0, y: 0, width: 1876, height: 1080)
        XCTAssertEqual(constrainedWindowFrame(screen, display: screen, visible: rightDock), rightDock)
        XCTAssertNil(constrainedWindowFrame(rightDock, display: screen, visible: rightDock))
        let secondary = CGRect(x: -1000, y: 0, width: 1000, height: 800)
        let visible = CGRect(x: -956, y: 24, width: 956, height: 776)
        XCTAssertEqual(constrainedWindowFrame(CGRect(x: -1000, y: 0, width: 600, height: 400),
                                               display: secondary, visible: visible),
                       CGRect(x: -956, y: 24, width: 600, height: 400))
        XCTAssertNil(constrainedWindowFrame(CGRect(x: -50, y: 20, width: 200, height: 100),
                                            display: secondary, visible: visible))
    }

    func testProjectedWindowFrameHandlesDisconnectedAndSpanningDisplays() {
        let laptop = (display: CGRect(x: 0, y: 0, width: 1440, height: 900),
                      visible: CGRect(x: 0, y: 25, width: 1440, height: 830))
        // Window previously on an unplugged 4K external monitor to the right.
        let disconnected = CGRect(x: 1600, y: 100, width: 1800, height: 1000)
        let projected = projectedWindowFrame(disconnected, screens: [laptop])
        XCTAssertEqual(projected, CGRect(x: 0, y: 25, width: 1440, height: 830))
        // Window overhanging the left edge of the only connected display.
        let overhanging = CGRect(x: -100, y: 100, width: 600, height: 400)
        XCTAssertEqual(projectedWindowFrame(overhanging, screens: [laptop]),
                       CGRect(x: 0, y: 100, width: 600, height: 400))
    }

    func testLargestVisibleIntersectionWinsInEitherDisplayOrder() {
        let left = (display: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    visible: CGRect(x: 0, y: 20, width: 1000, height: 780))
        let right = (display: left.display.offsetBy(dx: 1000, dy: 0),
                     visible: left.visible.offsetBy(dx: 1000, dy: 0))
        let spanning = CGRect(x: 900, y: 100, width: 600, height: 400)
        for screens in [[left, right], [right, left]] {
            XCTAssertEqual(projectedWindowFrame(spanning, screens: screens),
                           CGRect(x: 1000, y: 100, width: 600, height: 400))
        }
        let offscreen = view(1500)
        XCTAssertFalse(namedFrameMatches(offscreen, offscreen, screens: [left]))
    }

    func testOnlyWordFilesMissingAnAdditionalViewNeedTheFocusGate() throws {
        let single = view(0, "/one.docx")
        let missing = [view(0, "/two.docx"), view(500, "/two.docx")]
        let complete = [view(0, "/three.docx"), view(500, "/three.docx")]
        let singlePath = try XCTUnwrap(single.file)
        let missingPath = try XCTUnwrap(missing[0].file)
        let completePath = try XCTUnwrap(complete[0].file)
        let groups = [singlePath: [single], missingPath: missing, completePath: complete]
        XCTAssertEqual(wordLayoutFilesNeedingFocus(groups, observed: [single, missing[0]] + complete), [missingPath])
    }

    func testNativeSecondViewsReturnOnce() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OFFICE_RESUME_TEST_SECOND_VIEWS"] == "1",
                          "Requires the interactive Office fixture run")
        let root = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/OfficeResume/Resources/EditorSeeds")
        for (app, ext) in [(Office.word, "docx"), (.excel, "xlsx"), (.powerpoint, "pptx")] {
            let file = root.appendingPathComponent(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: resources.appendingPathComponent("blank." + ext), to: file)
            let bundle = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.rawValue))
            let process = try await NSWorkspace.shared.open([file], withApplicationAt: bundle, configuration: .init())
            func views() throws -> [AXUIElement] { try windows(process).filter { documentURL($0) == file } }
            let arrival = await EditorWindowArrival(process: process)
            let initial = try await arrival.observe(views, until: { $0.count == 1 })
            XCTAssertEqual(initial.count, 1)
            let original = try XCTUnwrap(initial.first)
            let frame = OfficeResume.record(original)
            for _ in 0..<2 {
                let layout = try await beginNamedWindowLayout(app: app, savedWindows: [frame, frame], process: process) {}
                if case .foreground(let finish) = layout { try await finish() }
                XCTAssertEqual(try views().count, 2)
            }
            // Only close clean fixture windows whose AX document URL still matches.
            for _ in 0..<2 {
                let current = try views()
                guard let window = current.first else { break }
                let button = try XCTUnwrap(attribute(window, kAXCloseButtonAttribute))
                guard CFGetTypeID(button) == AXUIElementGetTypeID(),
                      AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success else {
                    throw Failure("Could not close the disposable view.")
                }
                _ = try await arrival.observe(views, until: { $0.count < current.count })
            }
            guard try views().isEmpty else { throw Failure("The disposable view remains open.") }
            try FileManager.default.removeItem(at: file)
        }
        try FileManager.default.removeItem(at: root)
    }
}
