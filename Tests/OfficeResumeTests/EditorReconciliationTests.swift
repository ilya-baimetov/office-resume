import XCTest
@testable import OfficeResume

final class EditorReconciliationTests: XCTestCase {
    func testEqualCountReplacementCannotAttachAnotherFilesURLToAnOldCaption() throws {
        let a = "First.docx", b = "Second.docx"
        let path = "/fixtures/" + b
        XCTAssertThrowsError(try editorWindowDocuments(.word, names: [a], parentPaths: ["/fixtures"], fullNames: [path], confirmedNames: [b]))
        // Issue 1: equal-count replacement or index skew must never associate Second.docx with First.docx.
        let mismatched = try editorWindowDocuments(.word, names: [a], parentPaths: ["/fixtures"], fullNames: [path], confirmedNames: [a])
        XCTAssertEqual(mismatched.map(\.location), [.unresolved])
        let capture = resolveEditorWindows(.word, observations: [(Window(), a)], documents: mismatched)
        XCTAssertTrue(capture.incomplete)
        XCTAssertTrue(capture.windows.isEmpty)

        // Duplicate basenames across directories and valid hidden-extension relative names resolve cleanly,
        // while empty, traversal, nested, and malformed entries remain unresolved (Issues 1 & 5).
        let docs = try editorWindowDocuments(
            .excel,
            names: ["Notes.xlsx", "Notes.xlsx", "Budget", "RelBudget", "Draft", "Empty", "DotDot", "Nested", "BadCloud"],
            parentPaths: ["/a", "/b", "/fixtures", "/fixtures", "", "/fixtures", "/fixtures", "/fixtures", "/fixtures"],
            fullNames: [
                "/a/Notes.xlsx",
                "/b/Notes.xlsx",
                "/fixtures/Budget.xlsx",
                "RelBudget.xlsx",
                "Draft",
                "",
                "../RelBudget.xlsx",
                "sub/Nested.xlsx",
                "https://example.test/doc%7c.xlsx",
            ],
            confirmedNames: ["Notes.xlsx", "Notes.xlsx", "Budget", "RelBudget", "Draft", "Empty", "DotDot", "Nested", "BadCloud"]
        )
        XCTAssertEqual(docs.map(\.location), [
            .named(URL(fileURLWithPath: "/a/Notes.xlsx")),
            .named(URL(fileURLWithPath: "/b/Notes.xlsx")),
            .named(URL(fileURLWithPath: "/fixtures/Budget.xlsx")),
            .named(URL(fileURLWithPath: "/fixtures/RelBudget.xlsx")),
            .untitled,
            .unresolved,
            .unresolved,
            .unresolved,
            .unresolved,
        ])
    }

    func testBothWindowReadersRejectContradictoryAndDirectoryRelativePaths() throws {
        let rows = [
            ["Budget.xlsx", "/client-a", "/client-b/Budget.xlsx"],
            ["Budget.xlsx", "", "/client-a/Budget.xlsx"],
            ["Budget.xlsx", "/client-a", "file:Budget.xlsx"],
            ["Budget.xlsx", "/client-a", "/client-a/Budget.xlsx/"],
            ["Budget.xlsx", "/client-a", "/client-a/Other.xlsx"],
            ["Budget", "/client-a/", "Budget.xlsx"],
            ["Budget.xlsx", "/client-a", "https://example.test/shared/Budget.xlsx"],
            ["Book1", "", "Book1"],
        ]
        let expected: [EditorDocumentLocation] = [
            .unresolved, .unresolved, .unresolved, .unresolved, .unresolved,
            .named(URL(fileURLWithPath: "/client-a/Budget.xlsx")),
            .named(try XCTUnwrap(URL(string: rows[6][2]))), .untitled
        ]
        let names = rows.map { $0[0] }
        let direct = try editorWindowDocuments(.excel, names: names, parentPaths: rows.map { $0[1] },
                                              fullNames: rows.map { $0[2] }, confirmedNames: names)
        let scripted = try decodeEditorWindowRows(JSONEncoder().encode(rows), app: .excel)
        XCTAssertEqual(direct.map(\.location), expected)
        XCTAssertEqual(scripted.map(\.location), expected)
        XCTAssertNil(editorDocumentURL("file:Budget.xlsx"))
    }

    func testBothWindowReadersRejectContradictoryCloudDirectories() throws {
        let rows = [
            ["Budget.xlsx", "https://example.test/client-a", "https://example.test/client-b/Budget.xlsx"],
            ["Budget.xlsx", "https://example.test:444/client-b", "https://example.test/client-b/Budget.xlsx"],
            ["Budget.xlsx", "https://other.test/client-b", "https://example.test/client-b/Budget.xlsx"],
            ["Budget.xlsx", "https://example.test/client%2Fa", "https://example.test/client/a/Budget.xlsx"],
            ["Budget.xlsx", "https://EXAMPLE.test:443/Team%20Documents/", "https://example.test/Team%20Documents/Budget.xlsx"],
            ["Budget.xlsx", "/Users/fixture/CloudStorage/Team Documents", "https://example.test/Team%20Documents/Budget.xlsx"],
        ]
        let names = rows.map { $0[0] }
        let direct = try editorWindowDocuments(.excel, names: names, parentPaths: rows.map { $0[1] },
                                              fullNames: rows.map { $0[2] }, confirmedNames: names)
        let fallback = try decodeEditorWindowRows(JSONEncoder().encode(rows), app: .excel)
        let cloud = try XCTUnwrap(URL(string: rows[4][2]))
        let expected: [EditorDocumentLocation] = [.unresolved, .unresolved, .unresolved, .unresolved, .named(cloud), .named(cloud)]
        XCTAssertEqual(direct.map(\.location), expected)
        XCTAssertEqual(fallback.map(\.location), expected)
    }

    func testOnlyAConfirmedUntitledWindowCanBeDroppedFromACompleteCapture() {
        let local = Window(file: URL(fileURLWithPath: "/fixtures/open.docx"))
        let prior = Window(file: URL(fileURLWithPath: "/fixtures/previous.docx"))
        func capture(_ caption: String?, _ paths: [String]) -> EditorWindowCapture {
            let rows = paths.map { EditorWindowDocument(.word, name: "Report", parent: $0.isEmpty ? "" : "cloud", fullName: $0) }
            return resolveEditorWindows(.word, observations: [(local, nil), (Window(), caption)], documents: rows)
        }
        for partial in [capture(nil, [""]), capture("Unknown", [""]),
                        capture("Report", ["/one/Report", "/two/Report"]), capture("Report", ["invalid path"])] {
            XCTAssertTrue(partial.incomplete)
            XCTAssertEqual(partial.reconciling(with: [prior]).map(\.file), [local.file, prior.file])
        }
        let untitled = capture("Report", [""])
        XCTAssertFalse(untitled.incomplete)
        XCTAssertEqual(untitled.reconciling(with: [prior]).map(\.file), [local.file])
        let cloud = "https://example.test/Report.docx"
        let named = capture("Report", [cloud])
        XCTAssertFalse(named.incomplete)
        XCTAssertEqual(named.windows.map(\.file), [local.file, URL(string: cloud)])
    }

    func testPartialInventoryReservesKnownPlacementsBeforeMatchingMovedViews() {
        let url = URL(fileURLWithPath: "/fixtures/book.xlsx")
        func view(_ x: Int, minimized: Bool = false) -> Window {
            Window(file: url, position: CGPoint(x: x, y: 10), size: CGSize(width: 640, height: 400), minimized: minimized)
        }
        let prior = [view(10), view(20), view(30)]
        let fixed = EditorWindowCapture(windows: [view(20)], incomplete: true).reconciling(with: prior)
        XCTAssertEqual(fixed.map(\.position), [view(20), view(10), view(30)].map(\.position))
        let mixed = EditorWindowCapture(windows: [view(99), view(30)], incomplete: true).reconciling(with: prior)
        XCTAssertEqual(Set(mixed.compactMap { $0.position?.x }).count, 3)
        let coincident = EditorWindowCapture(windows: [view(20, minimized: true)], incomplete: true)
            .reconciling(with: [view(20), view(20, minimized: true)])
        XCTAssertEqual(coincident.map(\.minimized), [true, false])
    }

    func testEditorWaitReadsOncePerEventAndOnceAtTheDeadline() async throws {
        let (events, signal) = AsyncStream<Void>.makeStream()
        signal.yield()
        signal.finish()
        var reads = 0
        let result = try await readOnOfficeEvents(events, read: {
            reads += 1
            return reads == 3
        }, until: { $0 })
        XCTAssertTrue(result)
        XCTAssertEqual(reads, 3)
    }

    func testRestoreJournalFlushesOnceOnSuccessAndPartialFailureAndReportsFlushErrors() async throws {
        var flushes = 0
        try await finishEditorJournal(flush: { flushes += 1 }) {}
        XCTAssertEqual(flushes, 1)
        do {
            try await finishEditorJournal(flush: { flushes += 1 }) { throw Failure("skipped") }
            XCTFail("A skipped item was reported as completed")
        } catch { XCTAssertEqual(error.localizedDescription, "skipped") }
        XCTAssertEqual(flushes, 2)
        do {
            try await finishEditorJournal(flush: { flushes += 1; throw Failure("flush failed") }) {}
            XCTFail("The final journal write was ignored")
        } catch { XCTAssertEqual(error.localizedDescription, "flush failed") }
        XCTAssertEqual(flushes, 3)
        do {
            try await finishEditorJournal(flush: { flushes += 1; throw Failure("flush failed") }) {
                throw CancellationError()
            }
            XCTFail("Cancellation must not be masked by flush errors")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(flushes, 4)
        do {
            try await finishEditorJournal(flush: { flushes += 1; throw Failure("flush failed") }) {
                throw RecoveryItemsSkipped(count: 2)
            }
            XCTFail("Simultaneous skip and journal write failure must fail")
        } catch {
            XCTAssertFalse(error is RecoveryItemsSkipped)
            XCTAssertTrue(error.localizedDescription.contains("2 recovery item(s)"))
            XCTAssertTrue(error.localizedDescription.contains("flush failed"))
        }
        XCTAssertEqual(flushes, 5)
    }

    func testReturnedObjectSelectsOnlyItsNewPathlessDocument() throws {
        let unrelated = EditorDocument(name: "Presentation1", path: "", saved: false)
        let created = EditorDocument(name: "Presentation2", path: "", saved: false)
        let named = EditorDocument(name: created.name, path: "/fixture.pptx", saved: true)
        XCTAssertNil(try createdEditorDocument(created.name, excluding: [], in: [unrelated, named]))
        XCTAssertEqual(try createdEditorDocument(created.name, excluding: [], in: [unrelated, named, created]), created)
        XCTAssertThrowsError(try createdEditorDocument(created.name, excluding: [created.name], in: [created]))
        XCTAssertThrowsError(try createdEditorDocument(created.name, excluding: [], in: [created, created]))
    }

    func testExcelTemplateRequiresExactPrivateBasenameAndNumericNativeSuffix() throws {
        let template = URL(fileURLWithPath: "/fixtures/Restore-717EFBAA-072F-45D6-87CB-72B6941FB41F.xltx")
        let stem = template.deletingPathExtension().lastPathComponent
        let valid = EditorDocument(name: stem + "3", path: "", saved: false)
        let unrelated = EditorDocument(name: "Book1", path: "", saved: false)
        let prefixOnly = EditorDocument(name: stem + "3 (copy)", path: "", saved: false)
        XCTAssertNil(try templateWorkbook(file: template, before: [], live: [unrelated, prefixOnly]))
        XCTAssertNil(try templateWorkbook(file: template, before: [valid.name], live: [valid]))
        XCTAssertEqual(try templateWorkbook(file: template, before: [], live: [unrelated, valid]), valid)
        XCTAssertThrowsError(try templateWorkbook(file: template, before: [], live: [valid, EditorDocument(name: stem + "4", path: "", saved: false)]))
    }

    func testOverlappingExcelWindowsRequireAUniquePathlessWorkbookAndAXTitle() throws {
        let file = URL(fileURLWithPath: "/fixtures/Restore-781E9B48-887C-45C5-A956-2B6429AE27CA.xltx")
        let name = file.deletingPathExtension().lastPathComponent + "1"
        let restored = EditorDocument(name: name, path: "", saved: false)
        let other = EditorDocument(name: "Book1", path: "", saved: true)
        // No window number is available for any of the three identical frames.
        func matches(_ documents: [EditorDocument], _ titles: [String?], before: [String]? = ["untitled:Book1"],
                     recorded: String? = nil, captions: [String]? = nil) throws -> [Int] {
            try templateWorkbookViewIndices(file: file, recordedName: recorded ?? name, beforeRestore: before,
                                            live: documents, captions: captions ?? [name], pathlessTitles: titles)
        }
        XCTAssertEqual(try matches([other, restored], ["Book1", name, "Book2"]), [1])
        XCTAssertEqual(try matches([restored], [name + ":2", name + ":1"], captions: [name + ":1", name + ":2"]), [1, 0])
        XCTAssertThrowsError(try matches([restored], [name, name]))
        XCTAssertThrowsError(try matches([restored], ["Other workbook"]))
        XCTAssertThrowsError(try matches([restored], [name], before: nil))
        XCTAssertThrowsError(try matches([restored], [name], before: ["untitled:" + name]))
        XCTAssertThrowsError(try matches([restored], [name], recorded: "Book1"))
        XCTAssertThrowsError(try matches([restored, restored], [name]))
        let savedAs = EditorDocument(name: name, path: "/fixtures/Saved.xlsx", saved: true)
        XCTAssertThrowsError(try matches([savedAs, other], [name]))
    }

    func testOnlyTheReferencedPrimaryMasterReceivesAUniqueHiddenShape() throws {
        let temp = try officeTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        func tool(_ bin: String, _ args: [String]) throws -> Data {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/" + bin)
            task.currentDirectoryURL = temp
            task.arguments = args
            task.standardOutput = pipe
            try task.run()
            let result = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw Failure("Could not construct template fixture") }
            return result
        }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/OfficeResume/Resources/EditorSeeds")
        let fixture = temp.appendingPathComponent("original.pptx")
        try FileManager.default.copyItem(at: resources.appendingPathComponent("blank.pptx"), to: fixture)
        let first = "ppt/slideMasters/slideMaster1.xml", primary = "ppt/slideMasters/slideMaster2.xml"
        let relationships = "ppt/_rels/presentation.xml.rels"
        let oldMaster = try tool("unzip", ["-p", fixture.path, first])
        let links = String(decoding: try tool("unzip", ["-p", fixture.path, relationships]), as: UTF8.self)
        for (part, data) in [(primary, oldMaster), (relationships, Data(links.replacingOccurrences(of: "slideMaster1.xml", with: "slideMaster2.xml").utf8))] {
            let url = temp.appendingPathComponent(part)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        _ = try tool("zip", ["-dq", fixture.path, relationships])
        _ = try tool("zip", ["-q", fixture.path, primary, relationships])
        let token = "123456781234123412341234567890ab"
        let before = try Data(contentsOf: fixture), output = temp.appendingPathComponent("transfer.potx")
        try editorTemplate(.powerpoint, package: fixture, output: output, staging: temp, marker: token)
        XCTAssertEqual(before, try Data(contentsOf: fixture))
        XCTAssertEqual(oldMaster, try tool("unzip", ["-p", output.path, first]))
        let xml = try XMLDocument(data: tool("unzip", ["-p", output.path, primary]))
        let shape = try XCTUnwrap(try xml.nodes(forXPath: "//*[local-name()='sp'][.//*[local-name()='cNvPr' and @name='OfficeResumeTransfer_\(token)' and @hidden='1']]").first)
        XCTAssertEqual(try shape.nodes(forXPath: ".//*[local-name()='t']").first?.stringValue, token)
    }

    func testInterruptedReceiptRequiresItsOwnLiveWindow() throws {
        let expected = LiveWindow(launch: 100, number: 81)
        let unrelated = LiveWindow(launch: 100, number: 82)
        func find(_ identity: LiveWindow) -> String? { identity == expected ? "owned window" : nil }
        XCTAssertThrowsError(try confirmedEditorWindow(nil, find: find))
        XCTAssertThrowsError(try confirmedEditorWindow(unrelated, find: find))
        XCTAssertEqual(try confirmedEditorWindow(expected, find: find), "owned window")
    }

    func testRepeatReopensMissingOriginalAndKeepsAnExistingDirtyCopy() async throws {
        let path = "/fixtures/one.xlsx"
        let unrelated = EditorDocument(name: "one.xlsx", path: "/elsewhere/one.xlsx", saved: true)
        let reopened = EditorDocument(name: "one.xlsx", path: path, saved: true)
        var calls: [String] = []
        let result = try await namedEditorDocument(path, live: [unrelated]) { calls.append($0); return reopened }
        XCTAssertEqual(calls, [path])
        XCTAssertEqual(result, reopened)
        let dirty = EditorDocument(name: "one.xlsx", path: path, saved: false)
        let retained = try await namedEditorDocument(path, live: [dirty]) { _ in XCTFail("Reopened an existing original"); return reopened }
        XCTAssertEqual(retained, dirty)
        do {
            _ = try await namedEditorDocument(path, live: []) { _ in unrelated }
            XCTFail("An unrelated workbook satisfied a reopen request")
        } catch { }
    }

    func testAdditionalViewsRequireAnUnambiguousHostTarget() throws {
        XCTAssertEqual(try untitledCaptionIndices(["Book1:1", "Book1:2"], titles: ["Book2", "Book1:2", "Book1:1"]), [2, 1])
        XCTAssertThrowsError(try untitledCaptionIndices(["Book1:1", "Book1:2"], titles: ["Book1:1", "Book2"]))
        XCTAssertThrowsError(try untitledCaptionIndices(["Book1", "Book1"], titles: ["Book1", "Book1"]))
        XCTAssertTrue(try needsAdditionalUntitledView(.excel, captured: 2, live: 1))
        XCTAssertFalse(try needsAdditionalUntitledView(.excel, captured: 2, live: 2))
        XCTAssertThrowsError(try needsAdditionalUntitledView(.excel, captured: 2, live: 3))
        XCTAssertThrowsError(try needsAdditionalUntitledView(.powerpoint, captured: 2, live: 1))
    }

    func testSubprocessIsolatesStderrFromStdoutAndEnforcesTimeout() throws {
        let data = try editorTool("/bin/sh", ["-c", "echo warning >&2; printf '[\"ok\"]'"])
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), ["ok"])
        XCTAssertThrowsError(try editorTool("/bin/sleep", ["10"], timeout: .milliseconds(200)))
    }

    func testCloudURLRejectsLowercasePipeAndNormalizesSpaces() async throws {
        XCTAssertNil(editorDocumentURL("https://example.test/doc%7c.docx"))
        let encoded = "https://example.test/My%20Docs/Plan.docx"
        let spaced = "https://example.test/My Docs/Plan.docx"
        XCTAssertEqual(editorDocumentURL(spaced)?.absoluteString, encoded)
        let reopened = EditorDocument(name: "Plan.docx", path: encoded, saved: true)
        let matched = try await namedEditorDocument(spaced, live: [reopened]) { _ in
            XCTFail("Normalized cloud document should match live inventory")
            return reopened
        }
        XCTAssertEqual(matched, reopened)
    }

    func testRetryTransientRetriesFastTransientErrorOnceAndSkipsNonTransientOrSlowFailures() async throws {
        var attempts = 0
        let ok = try retryTransient(delayMilliseconds: 10) {
            attempts += 1
            if attempts == 1 { throw Failure("Inventory changed") }
            return "recovered"
        }
        XCTAssertEqual(ok, "recovered")
        XCTAssertEqual(attempts, 2)

        for message in ["Editor automation timed out", "The original is read-only", "Outlook Automation: Denied"] {
            var count = 0
            XCTAssertThrowsError(try retryTransient(delayMilliseconds: 10) {
                count += 1
                throw Failure(message)
            })
            XCTAssertEqual(count, 1, "Non-transient failure must not retry: \(message)")
        }

        var slowCount = 0
        XCTAssertThrowsError(try retryTransient(delayMilliseconds: 10, maxFirstAttemptSeconds: 0.05) {
            slowCount += 1
            Thread.sleep(forTimeInterval: 0.08)
            throw Failure("Transient hiccup after slow call")
        })
        XCTAssertEqual(slowCount, 1)

        var asyncAttempts = 0
        let asyncResult = try await retryTransientAsync(delayMilliseconds: 10) {
            asyncAttempts += 1
            if asyncAttempts == 1 { throw Failure("Busy") }
            return 7
        }
        XCTAssertEqual(asyncResult, 7)
        XCTAssertEqual(asyncAttempts, 2)
    }

    func testResolveHFSPathHandlesBootVolumeSlashesAndRejectsNonHFS() {
        XCTAssertEqual(resolveHFSPath("Macintosh HD:Users:me:Q4/2026.docx", bootVolume: "Macintosh HD")?.path,
                       "/Users/me/Q4:2026.docx")
        XCTAssertNil(resolveHFSPath("/Users/me/Doc.docx", bootVolume: "Macintosh HD"))
        XCTAssertNil(resolveHFSPath("https://example.test/Doc.docx", bootVolume: "Macintosh HD"))
        XCTAssertNil(resolveHFSPath("Document1", bootVolume: "Macintosh HD"))
        XCTAssertNil(resolveHFSPath("UnmountedVol:Doc.docx", bootVolume: "Macintosh HD"))
    }
}
