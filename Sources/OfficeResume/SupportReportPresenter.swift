import AppKit

@MainActor
final class SupportReportPresenter: NSObject, NSSharingServiceDelegate {
    private static let recipient = "contact@officeresume.com"
    private var emailService: NSSharingService?
    private var pendingReport: String?

    func present(_ report: String) {
        let alert = NSAlert()
        alert.messageText = "Report a Problem"
        alert.informativeText = "Review the last 24 hours of diagnostic events below. Email Report opens a draft for you to review and send."
        alert.accessoryView = preview(report)
        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Copy Report")
        alert.addButton(withTitle: "Email Report…")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertSecondButtonReturn: copy(report)
        case .alertThirdButtonReturn: email(report)
        default: break
        }
    }

    private func preview(_ report: String) -> NSScrollView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 270))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        textView.string = report
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.setAccessibilityLabel("Diagnostic report preview")
        scrollView.documentView = textView
        return scrollView
    }

    private func email(_ report: String) {
        let items = [report]
        guard let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: items) else {
            showEmailFallback(report)
            return
        }
        pendingReport = report
        emailService = service
        service.delegate = self
        service.recipients = [Self.recipient]
        service.subject = "Office Resume problem report"
        service.perform(withItems: items)
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        guard sharingService === emailService else { return }
        pendingReport = nil
        emailService = nil
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        guard sharingService === emailService, let report = pendingReport else { return }
        pendingReport = nil
        emailService = nil
        if (error as NSError).code != NSUserCancelledError { showEmailFallback(report) }
    }

    private func showEmailFallback(_ report: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t open an email draft"
        alert.informativeText = "Copy the report to send it to \(Self.recipient) using your email app or webmail."
        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Copy Report")
        if alert.runModal() == .alertSecondButtonReturn { copy(report) }
    }

    private func copy(_ report: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }
}
