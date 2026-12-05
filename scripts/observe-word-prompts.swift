// Observe a disposable native acceptance run. Report counts only.
import AppKit
import ApplicationServices

guard CommandLine.arguments.count == 2, AXIsProcessTrusted() else {
    fputs("Prompt observation requires Accessibility.\n", stderr)
    exit(1)
}
let stopFile = CommandLine.arguments[1]
let started = ProcessInfo.processInfo.systemUptime
let inputTypes: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
var observedInput = false
var visiblePrompt = false
var promptCount = 0
var observations = 0
var unreadable = 0

func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, key as CFString, &result) == .success ? result : nil
}

func isDialog(_ e: AXUIElement) -> Bool {
    if value(e, kAXModalAttribute) as? Bool == true { return true }
    if value(e, kAXRoleAttribute) as? String == kAXSheetRole { return true }
    let subrole = value(e, kAXSubroleAttribute) as? String
    return subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole
}

print("ready")
fflush(stdout)
while !FileManager.default.fileExists(atPath: stopFile) {
    let elapsed = ProcessInfo.processInfo.systemUptime - started
    if inputTypes.contains(where: {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < elapsed
    }) { observedInput = true }
    var modal = false
    if let process = NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.Word").first {
        let app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] {
            if !windows.isEmpty { observations += 1 }
            for window in windows {
                if isDialog(window) { modal = true }
                if let children = value(window, kAXChildrenAttribute) as? [AXUIElement] {
                    if children.contains(where: isDialog) { modal = true }
                } else if !process.isTerminated {
                    unreadable += 1
                }
            }
        } else if !process.isTerminated {
            unreadable += 1
        }
    }
    if modal && !visiblePrompt { promptCount += 1 }
    visiblePrompt = modal
    Thread.sleep(forTimeInterval: 0.1)
}
print("Observed Word prompt appearances: \(promptCount). Intervening keyboard or mouse input: \(observedInput).")
print("Readable window samples: \(observations). Incomplete samples: \(unreadable).")
exit(observations > 0 && unreadable == 0 && promptCount == 0 && !observedInput ? 0 : 1)
