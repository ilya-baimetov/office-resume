import AppKit
import ApplicationServices
import Carbon

enum AutomationAccess: Equatable {
    case allowed, unasked, denied, closed, held, missing
    case unavailable(String)

    init(status: OSStatus) {
        switch status {
        case noErr: self = .allowed
        case OSStatus(errAEEventWouldRequireUserConsent): self = .unasked
        case OSStatus(errAEEventNotPermitted): self = .denied
        case OSStatus(procNotFound): self = .closed
        default: self = .unavailable("macOS error \(status)")
        }
    }

    var label: String {
        switch self {
        case .allowed: return "Allowed"
        case .unasked: return "Ready to request permission"
        case .denied: return "Denied · enable in Automation settings"
        case .closed: return "Closed · open to check permission"
        case .held: return "Closed · saved session is pending"
        case .missing: return "Not installed"
        case let .unavailable(reason): return reason
        }
    }
}

extension Office {
    var displayName: String {
        switch self {
        case .word: return "Word"
        case .excel: return "Excel"
        case .powerpoint: return "PowerPoint"
        case .outlook: return "Outlook"
        }
    }
}

@MainActor
struct AutomationSetup {
    var installed: (Office) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.rawValue) }
    var pid: (Office) -> pid_t? = { $0.running?.processIdentifier }
    static func mayOpenHosts(sessions: URL, word: URL) throws -> Bool {
        let session = try PlannedSession.read(sessions)
        if session?.pendingHosts().isEmpty == false || session?.outstandingOutlook?.isEmpty == false { return false }
        if try wordMonitorState(word)?.pending == true { return false }
        return try !Office.allCases.contains { try interruptedHost($0, in: sessions) != nil }
    }
    var mayOpen: () throws -> Bool = { try mayOpenHosts(sessions: plannedSessionRoot, word: wordSessionRoot) }
    var ready: (Office, pid_t) -> Bool = { app, pid in
        guard let process = app.running, process.processIdentifier == pid else { return false }
        return process.isFinishedLaunching && process.launchDate != nil
    }
    var open: (URL) async throws -> pid_t = { url in
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        let process = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        return process.processIdentifier
    }
    var probe: (pid_t, Bool) async -> AutomationAccess = { pid, ask in
        // The requesting process must be Office Resume. This call can block on a system dialog.
        await Task.detached {
            let target = NSAppleEventDescriptor(processIdentifier: pid)
            return AutomationAccess(status: AEDeterminePermissionToAutomateTarget(
                target.aeDesc, typeWildCard, typeWildCard, ask))
        }.value
    }

    func inspect(_ app: Office) async -> AutomationAccess {
        if let process = pid(app) { return await probe(process, false) }
        guard installed(app) != nil else { return .missing }
        do { return try mayOpen() ? .closed : .held }
        catch { return .unavailable("Cannot verify saved session") }
    }

    /// Quit binds to a captured process. Only explicit Resume may open a closed saved host.
    func requireForCommand(_ app: Office, capturedPID: pid_t? = nil) async throws {
        let process: pid_t
        if let existing = capturedPID ?? pid(app) {
            process = existing
        } else {
            guard let url = installed(app) else { throw Failure("\(app.displayName) is not installed.") }
            process = try await open(url)
        }
        for attempt in 0..<100 {
            if let current = pid(app), current != process { break }
            if ready(app, process) {
                let access = await probe(process, false)
                if access != .closed, let current = pid(app) {
                    guard current == process else { break }
                    guard access != .allowed else { return }
                    throw Failure("\(app.displayName) Automation: \(access.label). Open Office Resume Setup, select “Review permissions after installation”, choose Update Office Resume, and review \(app.displayName).")
                }
            }
            if attempt < 99 { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        throw Failure("Could not confirm the running \(app.displayName) instance for Automation. Retry when it has finished launching.")
    }

    func request(_ app: Office, allowLaunch: Bool, didLaunch: (Office, pid_t) -> Void) async -> AutomationAccess {
        var process = pid(app)
        if process == nil {
            guard let url = installed(app) else { return .missing }
            do {
                guard try mayOpen() else { return .held }
                guard allowLaunch else { return .closed }
                let launched = try await open(url)
                guard pid(app) == launched else { return .closed }
                for _ in 0..<20 where !ready(app, launched) {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                guard pid(app) == launched else { return .closed }
                didLaunch(app, launched)
                process = launched
            } catch { return .unavailable(error.localizedDescription) }
        }
        guard let process else { return .closed }
        let status = await probe(process, false)
        guard pid(app) == process else { return .closed }
        guard status == .unasked else { return status }
        return await probe(process, true)
    }

    func present(didLaunch: (Office, pid_t) -> Void) async {
        let review = NSAlert()
        review.messageText = "Set up Office Resume permissions"
        review.informativeText = "Allow Accessibility to restore windows, and Automation to control the Office apps you select. Selecting a closed app lets Office Resume open it to request permission."
        let accessibilityTrusted = AXIsProcessTrusted()
        let accessibility = NSButton(checkboxWithTitle: accessibilityTrusted ? "Accessibility · Allowed" : "Accessibility · Needs approval",
                                     target: nil, action: nil)
        accessibility.isEnabled = !accessibilityTrusted
        accessibility.state = .on
        var buttons: [Office: NSButton] = [:]
        var states: [Office: AutomationAccess] = [:]
        for app in Office.allCases {
            let state = await inspect(app)
            states[app] = state
            let button = NSButton(checkboxWithTitle: "\(app.displayName) · \(state.label)", target: nil, action: nil)
            button.isEnabled = state == .unasked || state == .closed
            button.state = state == .unasked || state == .allowed ? .on : .off
            buttons[app] = button
        }
        let rows = NSStackView(views: [accessibility] + Office.allCases.compactMap { buttons[$0] })
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.setFrameSize(rows.fittingSize)
        review.accessoryView = rows
        let canRequest = accessibility.isEnabled || buttons.values.contains(where: { $0.isEnabled })
        guard canRequest || states.values.contains(.denied) else { return }
        if canRequest { review.addButton(withTitle: "Request Access") }
        review.addButton(withTitle: canRequest ? "Later" : "Done")
        if states.values.contains(.denied) { review.addButton(withTitle: "Open Automation Settings") }
        NSApp.activate(ignoringOtherApps: true)
        let result = review.runModal()
        let settingsButton: NSApplication.ModalResponse = canRequest ? .alertThirdButtonReturn : .alertSecondButtonReturn
        if states.values.contains(.denied), result == settingsButton {
            openSettings()
            return
        }
        guard canRequest, result == .alertFirstButtonReturn else { return }
        let selected = Office.allCases.filter { buttons[$0]?.isEnabled == true && buttons[$0]?.state == .on }
        for app in selected {
            states[app] = await request(app, allowLaunch: states[app] == .closed, didLaunch: didLaunch)
        }
        if !selected.isEmpty && states.values.contains(.denied) {
            let summary = NSAlert()
            summary.messageText = "Office Automation permissions"
            summary.informativeText = Office.allCases.compactMap { app in states[app].map { "\(app.displayName) · \($0.label)" } }
                .joined(separator: "\n")
            summary.addButton(withTitle: "Done")
            summary.addButton(withTitle: "Open Automation Settings")
            NSApp.activate(ignoringOtherApps: true)
            if summary.runModal() == .alertSecondButtonReturn {
                openSettings()
                return
            }
        }
        if accessibility.isEnabled && accessibility.state == .on && !AXIsProcessTrusted() {
            let option = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([option: true] as CFDictionary)
        }
    }

    private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}
