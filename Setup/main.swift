import AppKit

@MainActor
final class SetupController: NSObject, NSApplicationDelegate {
    private let lifecycle = Lifecycle(home: FileManager.default.homeDirectoryForCurrentUser,
        payload: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Office Resume.app"),
        id: "local.office-resume.app", folder: ".OfficeResume")
    private var busy = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { self.showActions() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        busy ? .terminateCancel : .terminateNow
    }

    private func showActions() {
        let exists = lifecycle.hasInstallation
        let panel = NSAlert()
        if let iconURL = Bundle.main.url(forResource: "OfficeResume", withExtension: "icns") {
            panel.icon = NSImage(contentsOf: iconURL)
        }
        panel.messageText = "Office Resume Setup"
        panel.informativeText = exists
            ? "Update Office Resume for this account. Your saved sessions and settings will be kept."
            : "Install Office Resume in ~/Applications, or remove files and permissions left by an earlier installation."
        panel.addButton(withTitle: exists ? "Update Office Resume" : "Install Office Resume")
        panel.addButton(withTitle: "Remove Office Resume…")
        panel.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let permissions = NSButton(checkboxWithTitle: "Review permissions after installation",
                                  target: nil, action: nil)
        permissions.state = .on
        permissions.sizeToFit()
        panel.accessoryView = permissions
        let choice = panel.runModal()
        let removing = choice == .alertSecondButtonReturn
        guard choice == .alertFirstButtonReturn || removing else { NSApp.terminate(nil); return }
        if removing {
            let confirm = NSAlert()
            confirm.alertStyle = .warning
            confirm.messageText = "Permanently remove Office Resume?"
            confirm.informativeText = "This deletes the app and everything in ~/.OfficeResume, including recovery copies of untitled documents. It removes Open at Login and resets this app’s macOS privacy permissions. Your original Office documents and mailbox stay in place."
            confirm.addButton(withTitle: "Cancel")
            confirm.addButton(withTitle: "Remove").hasDestructiveAction = true
            guard confirm.runModal() == .alertSecondButtonReturn else { showActions(); return }
        }
        let review = permissions.state == .on
        busy = true
        Task {
            let result: NSAlert?
            do {
                if removing {
                    try await lifecycle.remove()
                    let confirmation = NSAlert()
                    confirmation.messageText = "Office Resume removed"
                    confirmation.informativeText = "The app’s files, login registration and privacy permissions were cleared for this account."
                    result = confirmation
                } else {
                    try await lifecycle.install(reviewAutomation: review)
                    result = nil
                }
            } catch {
                let warning = NSAlert()
                warning.alertStyle = .warning
                warning.messageText = removing ? "Removal did not finish" : "Installation did not finish"
                warning.informativeText = error.localizedDescription
                result = warning
            }
            busy = false
            if let result {
                NSApp.activate(ignoringOtherApps: true)
                result.runModal()
            }
            NSApp.terminate(nil)
        }
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let controller = SetupController()
    application.setActivationPolicy(.accessory)
    application.delegate = controller
    withExtendedLifetime(controller) { application.run() }
}
