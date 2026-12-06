import AppKit
import ApplicationServices

@MainActor
final class OfficeMenuController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menu = NSMenu()
    private let subscription = Subscription()
    private var displayedAccess = false
    private var displayedSubscriptionStatus = ""
    private var item: NSStatusItem?
    private var monitor: Task<Void, Never>?
    private enum Operation { case quit, resume, automation }
    private var setupLaunches: [Office: Date] = [:]
    private var operation: Operation?
    private var working: Bool { operation != nil }
    private var accessibilityTrusted = false
    private var accessTimer: Timer?
    private var monitorError: String?
    private var issue: (title: String, details: String)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = statusItem
        if let button = statusItem.button {
            button.image = Self.statusIcon()
            button.setAccessibilityLabel("Office Resume")
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        // Read our own authorization outside accessibility-driven menu inspection.
        accessibilityTrusted = AXIsProcessTrusted()
        subscription.load()
        let timer = Timer(timeInterval: 60, target: self, selector: #selector(recheckAccess), userInfo: nil, repeats: true)
        timer.tolerance = 3
        accessTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationDeactivated(_:)),
                                                          name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
        if ProcessInfo.processInfo.environment["OFFICE_RESUME_REVIEW_AUTOMATION"] == "1" {
            operation = .automation
            Task {
                await AutomationSetup().present { app, pid in
                    if let process = app.running, process.processIdentifier == pid {
                        self.setupLaunches[app] = process.launchDate
                    }
                }
                operation = nil
                startMonitorIfReady()
                refresh()
            }
        } else {
            startMonitorIfReady()
        }
        refresh()
        updateSubscription()
    }

    private static func statusIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 18), flipped: true) { _ in
            NSColor.black.setStroke()
            let back = NSBezierPath()
            back.move(to: NSPoint(x: 2, y: 11))
            back.line(to: NSPoint(x: 2, y: 4))
            back.curve(to: NSPoint(x: 4, y: 2), controlPoint1: NSPoint(x: 2, y: 2.9), controlPoint2: NSPoint(x: 2.9, y: 2))
            back.line(to: NSPoint(x: 15, y: 2))
            let front = NSBezierPath(roundedRect: NSRect(x: 5, y: 5, width: 15, height: 11), xRadius: 2, yRadius: 2)
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 9, y: 13))
            arrow.curve(to: NSPoint(x: 12, y: 10), controlPoint1: NSPoint(x: 9, y: 11), controlPoint2: NSPoint(x: 10, y: 10))
            arrow.line(to: NSPoint(x: 16, y: 10))
            arrow.move(to: NSPoint(x: 13.8, y: 8))
            arrow.line(to: NSPoint(x: 16, y: 10))
            arrow.line(to: NSPoint(x: 13.8, y: 12))
            for path in [back, front, arrow] {
                path.lineWidth = 1.6
                path.lineJoinStyle = .round
                path.lineCapStyle = .round
                path.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        working ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func applicationDeactivated(_ notification: Notification) {
        let process = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if process?.bundleIdentifier == "com.apple.systempreferences" { recheckAccess() }
    }

    @objc private func recheckAccess() {
        updateSubscription()
        let granted = AXIsProcessTrusted()
        guard granted != accessibilityTrusted else { return }
        accessibilityTrusted = granted
        if granted {
            monitorError = nil
            startMonitorIfReady()
        } else {
            monitor?.cancel()
        }
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
    }

    private func startMonitorIfReady() {
        guard subscription.enabled, monitor == nil, !working, monitorError == nil, accessibilityTrusted else { return }
        monitor = Task {
            do {
                try await watch(officeSupportDirectory.appendingPathComponent("Monitor", isDirectory: true),
                                setupLaunches: setupLaunches)
            } catch is CancellationError {
                // Recovery and permission changes can cancel the observer loop.
            } catch {
                monitorError = error.localizedDescription
            }
            monitor = nil
            startMonitorIfReady()
            refresh()
        }
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: "")
        row.target = self
        row.isEnabled = enabled
        menu.addItem(row)
        return row
    }

    private var currentIssue: (title: String, details: String)? {
        issue ?? monitorError.map { ("Couldn’t observe Office windows", $0) }
    }

    private func menuStatus() -> (symbol: String, label: String)? {
        if operation == .quit { return ("square.and.arrow.down", "Saving Office session…") }
        if operation == .resume { return ("arrow.clockwise", "Restoring Office session…") }
        if let currentIssue { return ("exclamationmark.triangle", currentIssue.title) }
        return nil
    }

    private func statusRow(_ title: String, value: String, icon: String, action: Selector) -> NSMenuItem {
        let row = NSMenuItem(title: title + " · " + value, action: action, keyEquivalent: "")
        row.target = self
        row.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        row.setAccessibilityLabel(title + ", " + value)
        return row
    }

    func accessibilityRow(granted: Bool) -> NSMenuItem {
        let value = granted ? "OK" : "Fix"
        let row = statusRow("Accessibility", value: value,
            icon: granted ? "accessibility.fill" : "accessibility", action: #selector(openAccessibility))
        let title = NSMutableAttributedString(string: row.title)
        title.addAttribute(.foregroundColor, value: granted ? NSColor.systemGreen : NSColor.systemRed,
                           range: (title.string as NSString).range(of: value, options: .backwards))
        row.attributedTitle = title
        row.setAccessibilityHelp("Opens Accessibility permissions in System Settings.")
        return row
    }

    private func addStatusRows(login: OpenAtLogin.State) {
        let loginValue: String
        switch login {
        case .on: loginValue = "On"
        case .off: loginValue = "Off"
        case .needsApproval: loginValue = "Pending"
        case .unavailable: loginValue = "Unavailable"
        }
        let loginRow = statusRow("Open at Login", value: loginValue,
            icon: login == .on ? "power.circle.fill" : "power.circle", action: #selector(toggleLogin))
        loginRow.isEnabled = login != .unavailable
        menu.addItem(loginRow)
        menu.addItem(accessibilityRow(granted: accessibilityTrusted))

        if let status = menuStatus() {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil)
            icon.setAccessibilityElement(false)
            let label = NSTextField(labelWithString: status.label)
            let notice = NSStackView(views: [icon, label])
            notice.spacing = 6
            notice.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
            notice.setFrameSize(notice.fittingSize)
            let row = NSMenuItem(title: status.label, action: nil, keyEquivalent: "")
            row.view = notice
            menu.addItem(row)
        }
        menu.addItem(.separator())
    }

    private func refresh() {
        menu.removeAllItems()
        let login = OpenAtLogin.state
        addStatusRows(login: login)
        if subscription.required {
            add(subscription.status, subscription.signedIn ? #selector(openBilling) : #selector(signIn))
            if subscription.signedIn {
                add("Refresh Access", #selector(refreshSubscription))
                add("Sign Out", #selector(signOut), enabled: !working)
            }
            menu.addItem(.separator())
        }
        let trusted = accessibilityTrusted
        let available = Office.allCases.contains { $0.running != nil }
        add("Quit Office", #selector(quitOffice),
            enabled: available && trusted && !working && subscription.enabled)
        let hasSession = hasPlannedSession() || FileManager.default.fileExists(atPath: wordSessionRoot.appendingPathComponent("state.json").path)
        add("Resume Office", #selector(resumeOffice),
            enabled: hasSession && trusted && !working && subscription.enabled)
        if currentIssue != nil { add("Show Issue Details…", #selector(showIssue)) }

        if login == .needsApproval {
            menu.addItem(.separator())
            add("Approve Login Item…", #selector(openLoginSettings))
        }
        menu.addItem(.separator())
        let quit = add("Quit", #selector(closeApp), enabled: !working)
        quit.setAccessibilityLabel("Quit")
        quit.attributedTitle = NSAttributedString(string: quit.title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize)
        ])
    }

    @objc private func openAccessibility() {
        menu.cancelTracking()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showDetails(_ title: String, _ details: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = details
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func showIssue() {
        guard let current = currentIssue else { return }
        issue = nil
        showDetails(current.title, current.details)
        refresh()
    }

    @objc private func openLoginSettings() {
        menu.cancelTracking()
        OpenAtLogin.openSettings()
    }

    @objc private func toggleLogin() {
        do { try OpenAtLogin.toggle() }
        catch { issue = ("Login item needs attention", error.localizedDescription) }
        refresh()
    }

    @objc private func quitOffice() { runCommand(quit: true) }
    @objc private func resumeOffice() { runCommand(quit: false) }

    private func runCommand(quit: Bool) {
        guard subscription.enabled, !working else { return }
        operation = quit ? .quit : .resume
        let observing = monitor
        observing?.cancel()
        issue = nil
        refresh()
        Task {
            await observing?.value
            do {
                _ = quit ? try await quitPlannedOffice() : try await resumePlannedOffice()
            } catch {
                issue = (quit ? "Quit Office needs attention" : "Restore needs attention", error.localizedDescription)
            }
            operation = nil
            startMonitorIfReady()
            refresh()
        }
    }

    private func reconcileSubscription() {
        let enabled = subscription.enabled
        let status = subscription.status
        if enabled != displayedAccess {
            if enabled { startMonitorIfReady() }
            else { monitor?.cancel() }
        }
        if enabled != displayedAccess || status != displayedSubscriptionStatus {
            displayedAccess = enabled
            displayedSubscriptionStatus = status
            refresh()
        }
    }

    private func updateSubscription(force: Bool = false) {
        guard subscription.required else { return }
        reconcileSubscription()
        Task {
            do { try await subscription.refresh(force: force) }
            catch { if force { showDetails("Couldn’t refresh access", error.localizedDescription) } }
            reconcileSubscription()
        }
    }

    @objc private func refreshSubscription() { updateSubscription(force: true) }

    @objc private func signIn() {
        menu.cancelTracking()
        let alert = NSAlert()
        alert.messageText = "Sign in to Office Resume"
        alert.informativeText = "Verify your email to start your 30-day trial. No card is required."
        alert.addButton(withTitle: "Send Sign-In Link")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
        field.placeholderString = "Email address"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let email = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await subscription.start(email: email)
                showDetails("Check your email", "Confirm the link and click Open Office Resume on this Mac.")
            } catch { showDetails("Couldn’t send sign-in link", error.localizedDescription) }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard subscription.required else { return }
        for url in urls {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "office-resume", parts.host == "account", parts.path == "/complete" else { continue }
            if let code = parts.queryItems?.first(where: { $0.name == "code" })?.value,
               code.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil, subscription.waitingForEmail {
                Task {
                    do { try await subscription.complete(code: code) }
                    catch { showDetails("Couldn’t sign in", error.localizedDescription) }
                    reconcileSubscription()
                }
            } else if parts.queryItems?.contains(where: { $0.name == "action" && $0.value == "billingRefresh" }) == true {
                updateSubscription(force: true)
            }
        }
    }

    @objc private func openBilling() {
        Task {
            do { _ = NSWorkspace.shared.open(try await subscription.billingPage()) }
            catch { showDetails("Couldn’t open billing", error.localizedDescription) }
        }
    }

    @objc private func signOut() {
        do { try subscription.signOut() }
        catch { showDetails("Couldn’t sign out", error.localizedDescription) }
        reconcileSubscription()
    }

    @objc private func closeApp() {
        monitor?.cancel()
        NSApp.terminate(nil)
    }
}
