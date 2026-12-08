#if OFFICE_RESUME_TEST_DRIVER
import AppKit
import Carbon

func runDiagnosticDriver() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "setup-word" where args.count == 1:
        try await setupWord()
    case "quit-office" where args.count == 1:
        print(try await quitPlannedOffice())
    case "resume-office" where args.count == 1:
        print(try await resumePlannedOffice())
    case "test-quit" where args.count > 2:
        let apps = try args.dropFirst(2).map { name in
            guard let app = Office(rawValue: name) else { throw Failure("Unknown Office app") }
            return app
        }
        print(try await quitPlannedOffice(root: try profileDestination(args[1]), apps: apps))
    case "test-resume" where args.count == 2:
        print(try await resumePlannedOffice(root: try profileDestination(args[1])))
    case "watch" where args.count == 1:
        try await watch(officeSupportDirectory.appendingPathComponent("Monitor", isDirectory: true))
    case "watch" where args.count == 2:
        try await watch(try profileDestination(args[1]), replayOutlook: { file in
            try await restoreOutlookSession(from: file, authorizeOnLaunch: true) { index, error in
                FileHandle.standardError.write(Data("Outlook fixture item \(index) skipped: \(error.localizedDescription)\n".utf8))
            }
        })
    case "probe" where args.count == 1:
        print("Accessibility trusted: \(AXIsProcessTrusted())")
        report(snapshot())
        for app in Office.allCases {
            guard let process = app.running else { continue }
            let target = NSAppleEventDescriptor(processIdentifier: process.processIdentifier)
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
            print("\(app) Automation preflight: \(status)")
            if app == .excel, status == noErr {
                do { print("Excel workbooks: " + (try excelInventory(target))) }
                catch { print("Excel workbook inventory unavailable: " + error.localizedDescription) }
            }
        }
    case "capture-outlook" where args.count == 2, "restore-outlook" where args.count == 2:
        try outlook(args[0] == "capture-outlook" ? "capture" : "restore", file: try profileDestination(args[1]))
    case "capture" where args.count == 2:
        let destination = try profileDestination(args[1])
        let state = snapshot()
        report(state)
        guard !state.apps.isEmpty else { throw Failure("No accessible Office session") }
        let data = try JSONEncoder().encode(state)
        // Do not replace an earlier checkpoint with an empty or incomplete observation.
        try data.write(to: destination, options: .withoutOverwriting)
        print("Wrote window metadata. Unsaved content and Outlook drafts require separate capture.")
    case "restore" where args.count == 2:
        let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        try await restore(JSONDecoder().decode(Snapshot.self, from: data))
    default:
        throw Failure("Usage: office-resume setup-word | quit-office | resume-office | probe-word-capture | watch [PROFILE-DIRECTORY] | probe | capture NEW-FILE.json | restore FILE.json | capture-outlook NEW-FILE.json | restore-outlook FILE.json")
    }
}

#endif
