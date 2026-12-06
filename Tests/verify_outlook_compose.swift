import AppKit
import ApplicationServices

// Fixture identity only. Do not read or print mailbox content.
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
guard AXIsProcessTrusted(), let process = NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.Outlook").first else { exit(2) }
let app = AXUIElementCreateApplication(process.processIdentifier)
AXUIElementSetMessagingTimeout(app, 1)
guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { exit(2) }
var subjects: [String] = []
for window in windows {
    var pending = [window], seen = Set<AXUIElement>(), fields: [String] = []
    var send = false
    while let item = pending.popLast() {
        guard seen.insert(item).inserted else { continue }
        guard seen.count < 4096 else { exit(2) }
        let role = attribute(item, kAXRoleAttribute) as? String
        if attribute(item, kAXIdentifierAttribute) as? String == "subjectTextField" {
            guard let subject = attribute(item, kAXValueAttribute) as? String else { exit(2) }
            fields.append(subject)
        }
        if role == kAXButtonRole, attribute(item, kAXTitleAttribute) as? String == "Send" { send = true }
        if role == kAXSheetRole { exit(2) }
        if ![kAXTableRole, kAXOutlineRole, kAXTextAreaRole].contains(role ?? "") {
            pending += attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
    }
    guard fields.count <= 1, !send || fields.count == 1 else { exit(2) }
    subjects += fields
}
exit(subjects.sorted() == CommandLine.arguments.dropFirst().sorted() ? 0 : 1)
