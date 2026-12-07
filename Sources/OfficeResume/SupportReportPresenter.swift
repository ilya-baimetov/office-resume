import AppKit

@MainActor
final class SupportReportPresenter {
    func present(_ report: SupportReport, send: (UUID, SupportReport) async throws -> UUID) async {
        let text = report.text
        let alert = NSAlert()
        alert.messageText = "Report a Problem"
        alert.informativeText = "Review the diagnostic events below. Send Report shares this log with Office Resume support. If you’re signed in, the report is linked to your account."
        alert.accessoryView = preview(text)
        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Copy Report")
        alert.addButton(withTitle: "Send Report")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertSecondButtonReturn: copy(text); return
        case .alertThirdButtonReturn: break
        default: return
        }

        // Retries reuse the same ID in case the Worker stored the report before the connection failed.
        let id = UUID()
        while true {
            do {
                let incident = try await send(id, report).uuidString.lowercased()
                let receipt = NSAlert()
                receipt.messageText = "Report sent"
                receipt.informativeText = "Keep this incident ID if you need to follow up with support."
                let field = NSTextField(labelWithString: incident)
                field.isSelectable = true
                receipt.accessoryView = field
                receipt.addButton(withTitle: "Done")
                receipt.addButton(withTitle: "Copy Incident ID")
                NSApp.activate(ignoringOtherApps: true)
                if receipt.runModal() == .alertSecondButtonReturn { copy(incident) }
                return
            } catch {
                let failure = NSAlert()
                failure.messageText = "Couldn’t send the report"
                failure.informativeText = error.localizedDescription
                failure.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
                failure.addButton(withTitle: "Try Again")
                failure.addButton(withTitle: "Copy Report")
                NSApp.activate(ignoringOtherApps: true)
                switch failure.runModal() {
                case .alertSecondButtonReturn: continue
                case .alertThirdButtonReturn: copy(text)
                default: break
                }
                return
            }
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

    private func copy(_ report: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }
}
