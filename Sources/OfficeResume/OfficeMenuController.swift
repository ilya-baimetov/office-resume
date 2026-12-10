import AppKit
import ApplicationServices

@MainActor
final class OfficeMenuController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menu = NSMenu()
    private let subscription = Subscription()
    private let updates = OfficeUpdates()
    private let supportLog = SupportLog()
    private let supportReport = SupportReportPresenter()
    private var presentingSupportReport = false
    private var displayedAccess = false
    private var displayedSubscriptionStatus: AccessStatus?
    private var refreshingAccess = false
    private weak var accessRefreshButton: NSButton?
    private var item: NSStatusItem?
    private var showingUpdateConfirmation = false
    private var monitor: Task<Void, Never>?
    private enum Operation { case quit, resume, automation }
    private var setupLaunches: [Office: Date] = [:]
    private var operation: Operation?
    private var commandTask: Task<Void, Never>?
    private var working: Bool { operation != nil }
    private var accessibilityTrusted = false
    private var entitlementDeadline: Task<Void, Never>?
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
        let initialPermission: SupportOutcome = accessibilityTrusted ? .granted : .denied
        Task {
            await supportLog.record(.app, .start, .started)
            if OfficeUpdates.isInstalled,
               let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init),
               await supportLog.recordRelaunch(runningBuild: build) {
                showUpdateConfirmation()
            }
            await supportLog.record(.accessibility, .permission, initialPermission)
        }
        subscription.load()
        updates.start(supportLog: supportLog, coverage: { [subscription] in subscription.updateCoverage }) {
            [weak self] in self?.refresh()
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationDeactivated(_:)),
                                                          name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceWoke(_:)),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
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

    private static func statusIcon(updateAvailable: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: updateAvailable ? 26 : 22, height: 18), flipped: true) { _ in
            NSColor.black.setStroke()
            let back = NSBezierPath()
            back.move(to: NSPoint(x: 2, y: 11))
            back.line(to: NSPoint(x: 2, y: 4))
            back.curve(to: NSPoint(x: 4, y: 2), controlPoint1: NSPoint(x: 2, y: 2.9), controlPoint2: NSPoint(x: 2.9, y: 2))
            back.line(to: NSPoint(x: 15, y: 2))
            let front = NSBezierPath(roundedRect: NSRect(x: 5, y: 5, width: 15, height: 11), xRadius: 2, yRadius: 2)
            for path in [back, front] {
                path.lineWidth = 1.6
                path.lineJoinStyle = .round
                path.lineCapStyle = .round
                path.stroke()
            }
            let arrow = NSBezierPath()
            arrow.appendArc(withCenter: NSPoint(x: 12.5, y: 10.5), radius: 3.4,
                            startAngle: 37, endAngle: 350, clockwise: false)
            arrow.lineWidth = 1.2
            arrow.lineCapStyle = .round
            arrow.stroke()

            NSColor.black.setFill()
            let arrowhead = NSBezierPath()
            arrowhead.move(to: NSPoint(x: 14.5, y: 9.1))
            arrowhead.line(to: NSPoint(x: 16.95, y: 8.75))
            arrowhead.line(to: NSPoint(x: 15.95, y: 10.65))
            arrowhead.close()
            arrowhead.fill()
            if updateAvailable {
                NSBezierPath(ovalIn: NSRect(x: 21, y: 1, width: 4, height: 4)).fill()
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
        entitlementDeadline?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func applicationDeactivated(_ notification: Notification) {
        let process = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if process?.bundleIdentifier == "com.apple.systempreferences" { recheckAccess() }
    }

    @objc private func recheckAccess() {
        let granted = AXIsProcessTrusted()
        guard granted != accessibilityTrusted else { return }
        accessibilityTrusted = granted
        Task { await supportLog.record(.accessibility, .permission, granted ? .granted : .denied) }
        if granted {
            monitorError = nil
            startMonitorIfReady()
        } else {
            monitor?.cancel()
        }
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) {
        recheckAccess()
        updateSubscription()
    }

    @objc private func workspaceWoke(_ notification: Notification) {
        updateSubscription()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
    }

    private func startMonitorIfReady() {
        guard subscription.enabled, monitor == nil, !working, monitorError == nil, accessibilityTrusted else { return }
        monitor = Task {
            do {
                try await watch(officeSupportDirectory.appendingPathComponent("Monitor", isDirectory: true),
                                setupLaunches: setupLaunches, supportLog: supportLog)
            } catch is CancellationError {
                // Recovery and permission changes can cancel the observer loop.
            } catch {
                await supportLog.record(.monitoring, .finish, .failed, error: error)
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

    func accessRow(status: AccessStatus, canRefresh: Bool = true) -> NSMenuItem {
        let signedIn = status != .signedOut
        let description = "Access, " + status.title
        let label = NSTextField(labelWithString: "Access · " + status.title)
        let title = NSMutableAttributedString(string: label.stringValue, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        let color: NSColor = switch status {
        case .trial, .complimentary, .active, .lifetime(_, true): .systemGreen
        case .inactive, .lifetime(_, false): .systemOrange
        case .signedOut: .secondaryLabelColor
        }
        title.addAttribute(.foregroundColor, value: color,
                           range: (title.string as NSString).range(of: status.title, options: .backwards))
        label.attributedStringValue = title
        label.setAccessibilityLabel(description)

        let account = NSButton(title: signedIn ? "Account…" : "Sign In…", target: self, action: #selector(showAccount))
        account.controlSize = .small
        account.bezelStyle = .rounded
        account.setAccessibilityLabel(signedIn ? "Account" : "Sign In")

        let controls = NSStackView(views: [label])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 8
        controls.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        accessRefreshButton = nil
        if signedIn && canRefresh {
            let icon = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil) ?? NSImage()
            let refresh = NSButton(image: icon, target: self, action: #selector(refreshSubscription))
            refresh.controlSize = .small
            refresh.bezelStyle = .rounded
            refresh.toolTip = "Refresh Access (⌘R)"
            refresh.setAccessibilityLabel("Refresh Access")
            refresh.isEnabled = !refreshingAccess
            controls.addArrangedSubview(refresh)
            accessRefreshButton = refresh
        }
        controls.addArrangedSubview(account)
        controls.setFrameSize(controls.fittingSize)
        let row = NSMenuItem(title: description, action: #selector(showAccount), keyEquivalent: "")
        row.target = self
        row.setAccessibilityLabel(description)
        row.view = controls
        return row
    }

    private func addStatusRows(login: OpenAtLogin.State) {
        menu.addItem(accessibilityRow(granted: accessibilityTrusted))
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
        if updates.configured {
            let updateTitle: String
            if updates.installing { updateTitle = "Installing Update…" }
            else if updates.available { updateTitle = OfficeUpdates.downloadTitle }
            else if updates.interactive { updateTitle = "Checking for Updates…" }
            else { updateTitle = "Check for Updates…" }
            let row = add(updateTitle, #selector(checkForUpdates), enabled: !working && !updates.interactive && updates.canCheck)
            row.image = NSImage(systemSymbolName: updates.available ? "arrow.down.circle.fill" : "arrow.down.circle",
                                accessibilityDescription: nil)
        }
        if subscription.required {
            menu.addItem(accessRow(status: subscription.status, canRefresh: subscription.signedIn))
            if subscription.signedIn {
                let shortcut = NSMenuItem(title: "Refresh Access", action: #selector(refreshSubscription), keyEquivalent: "r")
                shortcut.target = self
                shortcut.isHidden = true
                shortcut.allowsKeyEquivalentWhenHidden = true
                menu.addItem(shortcut)
            }
        }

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

    private func showUpdateConfirmation() {
        showingUpdateConfirmation = true
        refreshStatusButton()
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            self?.showingUpdateConfirmation = false
            self?.refreshStatusButton()
        }
    }

    private func refreshStatusButton() {
        guard let button = item?.button else { return }
        let label: String
        if showingUpdateConfirmation { label = "Office Resume, update installed" }
        else if updates.available { label = "Office Resume, update available" }
        else { label = "Office Resume" }
        guard button.accessibilityLabel() != label else { return }
        button.title = showingUpdateConfirmation ? "Updated" : ""
        button.imagePosition = showingUpdateConfirmation ? .imageLeft : .imageOnly
        button.image = Self.statusIcon(updateAvailable: updates.available && !showingUpdateConfirmation)
        button.setAccessibilityLabel(label)
    }

    private func refresh() {
        menu.removeAllItems()
        refreshStatusButton()
        let login = OpenAtLogin.state
        addStatusRows(login: login)
        let trusted = accessibilityTrusted
        let available = Office.allCases.contains { $0.running != nil }
        add("Quit Office", #selector(quitOffice),
            enabled: available && trusted && !working && !updates.interactive && subscription.enabled)
        let hasSession = hasPlannedSession() || hasMonitoredSession(in: officeSupportDirectory.appendingPathComponent("Monitor"))
            || FileManager.default.fileExists(atPath: wordSessionRoot.appendingPathComponent("state.json").path)
        add("Resume Office", #selector(resumeOffice),
            enabled: hasSession && trusted && !working && !updates.interactive && subscription.enabled)
        if currentIssue != nil { add("Show Issue Details…", #selector(showIssue)) }

        if login == .needsApproval {
            menu.addItem(.separator())
            add("Approve Login Item…", #selector(openLoginSettings))
        }
        menu.addItem(.separator())
        add("Report a Problem…", #selector(showSupportReport))
        let quit = add("Quit", #selector(closeApp), enabled: !updates.installing)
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

    @objc private func checkForUpdates() {
        guard !working else { return }
        menu.cancelTracking()
        updates.check()
    }

    private func showDetails(_ title: String, _ details: String, offerReport: Bool = false) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = details
        if offerReport {
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Report a Problem…")
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, offerReport { showSupportReport() }
    }

    @objc private func showIssue() {
        guard let current = currentIssue else { return }
        issue = nil
        if monitorError != nil {
            monitorError = nil
            startMonitorIfReady()
        }
        showDetails(current.title, current.details, offerReport: true)
        refresh()
    }

    @objc private func showSupportReport() {
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.presentSupportReport() }
        }
    }

    private func presentSupportReport() {
        guard !presentingSupportReport else { return }
        presentingSupportReport = true
        let officeVersions = Dictionary(uniqueKeysWithValues: Office.allCases.compactMap { app -> (Office, String)? in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.rawValue),
                  let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
            return (app, version)
        })
        Task {
            defer { presentingSupportReport = false }
            let report = await supportLog.report(
                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                macOS: ProcessInfo.processInfo.operatingSystemVersion, officeVersions: officeVersions)
            await supportReport.present(report) { id, report in
                try await subscription.sendSupportReport(report, id: id)
            }
        }
    }

    @objc private func openLoginSettings() {
        menu.cancelTracking()
        OpenAtLogin.openSettings()
    }

    @objc private func toggleLogin() {
        do { try OpenAtLogin.toggle() }
        catch {
            issue = ("Login item needs attention", error.localizedDescription)
            Task { await supportLog.record(.login, .finish, .failed, error: error) }
        }
        refresh()
    }

    @objc private func quitOffice() { runCommand(quit: true) }
    @objc private func resumeOffice() { runCommand(quit: false) }

    private func runCommand(quit: Bool) {
        guard subscription.enabled, !working, !updates.interactive else { return }
        operation = quit ? .quit : .resume
        let observing = monitor
        observing?.cancel()
        issue = nil
        refresh()
        commandTask = Task {
            let command: SupportOperation = quit ? .quitOffice : .resumeOffice
            let started = ContinuousClock.now
            await supportLog.record(command, .start, .started)
            await observing?.value
            do {
                _ = quit ? try await quitPlannedOffice(supportLog: supportLog) : try await resumePlannedOffice(supportLog: supportLog)
                await supportLog.record(command, .finish, .succeeded, started: started)
            } catch let warning as QuitRecoveryWarning {
                issue = ("Office closed. Check your recent work", warning.details)
                await supportLog.record(command, .finish, .succeeded, error: warning, started: started)
            } catch {
                if quit { issue = ("Quit Office was incomplete", error.localizedDescription) }
                else if let layout = error as? ResumeLayoutIssue {
                    if !layout.otherErrors.isEmpty {
                        issue = ("Some Office windows could not be restored", layout.otherErrors.joined(separator: "\n"))
                    }
                } else {
                    issue = ("Some Office windows could not be restored", error.localizedDescription)
                }
                await supportLog.record(command, .finish, .failed, error: error, started: started)
            }
            commandTask = nil
            operation = nil
            monitorError = nil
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

    private func scheduleEntitlementDeadline() {
        entitlementDeadline?.cancel()
        entitlementDeadline = nil
        guard subscription.signedIn, let deadline = subscription.accessDeadline else { return }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return }
        let billingBoundary = subscription.endsAtPaidBillingBoundary
        entitlementDeadline = Task { [weak self] in
            // Renew an expiring cache in advance. A paid period needs the
            // post-renewal state, which is only available at its boundary.
            if remaining > 60 && !billingBoundary {
                do { try await Task.sleep(for: .seconds(remaining - 60)) }
                catch { return }
                guard let self, self.subscription.accessDeadline == deadline else { return }
                do { try await self.subscription.refresh() }
                catch { await self.supportLog.record(.access, .refresh, .failed, error: error) }
                guard !Task.isCancelled else { return }
                self.reconcileSubscription()
                if self.subscription.accessDeadline != deadline {
                    self.scheduleEntitlementDeadline()
                    return
                }
            }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard let self, self.subscription.accessDeadline == deadline else { return }
            self.reconcileSubscription()
            if billingBoundary { await self.refreshAfterBillingBoundary() }
        }
    }

    private func refreshAfterBillingBoundary() async {
        do {
            try await subscription.refresh(force: true)
            if !subscription.enabled && subscription.signedIn {
                // Let a delayed billing webhook or the Worker reconciliation
                // finish. This is one follow-up for this billing boundary.
                try await Task.sleep(for: .seconds(125))
                try await subscription.refresh(force: true)
            }
        } catch is CancellationError {
            return
        } catch {
            await supportLog.record(.access, .refresh, .failed, error: error)
        }
        guard !Task.isCancelled else { return }
        reconcileSubscription()
        scheduleEntitlementDeadline()
    }

    private func updateSubscription(force: Bool = false) {
        guard subscription.required, !force || (subscription.signedIn && !refreshingAccess) else { return }
        if force {
            refreshingAccess = true
            accessRefreshButton?.isEnabled = false
        }
        reconcileSubscription()
        Task {
            defer {
                if force {
                    refreshingAccess = false
                    accessRefreshButton?.isEnabled = subscription.signedIn
                }
            }
            do {
                try await subscription.refresh(force: force)
                if force { await supportLog.record(.access, .refresh, subscription.signedIn ? .succeeded : .denied) }
            }
            catch {
                await supportLog.record(.access, .refresh, .failed, error: error)
                if force, subscription.signedIn {
                    menu.cancelTracking()
                    showDetails("Couldn’t refresh access", error.localizedDescription)
                }
            }
            reconcileSubscription()
            scheduleEntitlementDeadline()
        }
    }

    @objc private func refreshSubscription() { updateSubscription(force: true) }

    @objc private func showAccount() {
        menu.cancelTracking()
        // Present after AppKit finishes tracking the menu's embedded controls.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.presentAccount() }
        }
    }

    private func presentAccount() {
        let status = subscription.status
        guard status != .signedOut else {
            signIn()
            return
        }

        let alert = NSAlert()
        alert.messageText = "Office Resume Account"
        alert.informativeText = subscription.accountDetails
        alert.addButton(withTitle: "Done")
        let signOutButton = alert.addButton(withTitle: "Sign Out")
        signOutButton.isEnabled = !working
        let hasBilling = switch status {
        case .complimentary, .lifetime: false
        default: true
        }
        if !subscription.signedIn {
            alert.addButton(withTitle: "Sign In Again…")
        } else if hasBilling {
            alert.addButton(withTitle: status == .active ? "Manage Subscription…" : "Purchase Options…")
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertSecondButtonReturn, !working { signOut() }
        if response == .alertThirdButtonReturn {
            if !subscription.signedIn { signIn() }
            else if hasBilling { openBilling() }
        }
    }

    private func signIn() {
        let alert = NSAlert()
        alert.messageText = "Sign in to Office Resume"
        alert.informativeText = "Verify your email to start your 15-day trial. No card is required."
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
            await supportLog.record(.access, .signIn, .started)
            do {
                try await subscription.start(email: email)
                showDetails("Check your email", "Confirm the link and click Open Office Resume on this Mac.")
            } catch {
                await supportLog.record(.access, .signIn, .failed, error: error)
                showDetails("Couldn’t send sign-in link", error.localizedDescription, offerReport: true)
            }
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
                    do {
                        try await subscription.complete(code: code)
                        await supportLog.record(.access, .signIn, .succeeded)
                    } catch {
                        await supportLog.record(.access, .signIn, .failed, error: error)
                        showDetails("Couldn’t sign in", error.localizedDescription, offerReport: true)
                    }
                    reconcileSubscription()
                    scheduleEntitlementDeadline()
                }
            } else if parts.queryItems?.contains(where: { $0.name == "action" && $0.value == "billingRefresh" }) == true {
                updateSubscription(force: true)
            }
        }
    }

    private func openBilling() {
        Task {
            do { _ = NSWorkspace.shared.open(try await subscription.billingPage()) }
            catch { showDetails("Couldn’t open billing", error.localizedDescription) }
        }
    }

    private func signOut() {
        do { try subscription.signOut() }
        catch { showDetails("Couldn’t sign out", error.localizedDescription) }
        reconcileSubscription()
        scheduleEntitlementDeadline()
    }

    @objc private func closeApp() {
        commandTask?.cancel()
        monitor?.cancel()
        NSApp.terminate(nil)
    }
}
