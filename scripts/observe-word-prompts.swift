// Observe a disposable native acceptance run. Report counts only.
import AppKit
import ApplicationServices

guard (2...4).contains(CommandLine.arguments.count), AXIsProcessTrusted() else {
    fputs("Prompt observation requires Accessibility.\n", stderr)
    exit(1)
}
let stopFile = CommandLine.arguments[1]
let bundleID = CommandLine.arguments.count >= 3 ? CommandLine.arguments[2] : "com.microsoft.Word"
let expectedProcesses = CommandLine.arguments.count == 4 ? Int(CommandLine.arguments[3]) : 2
guard let expectedProcesses, (1...2).contains(expectedProcesses) else { exit(2) }
let host = String(bundleID.split(separator: ".").last ?? "Office")
let inputTypes: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
func inputCounts() -> [UInt32] {
    inputTypes.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
}
let officeIDs = Set(["com.microsoft.word", "com.microsoft.excel", "com.microsoft.powerpoint", "com.microsoft.outlook"])
var lastInput = inputCounts()
var lastFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
var officeInput = 0, otherInput = 0, ambiguousInput = 0
var visiblePrompt = false
var promptCount = 0
var observationsByProcess: [pid_t: Int] = [:]
var unreadable = 0
var unavailableWindowLists = 0
var visibleDuringGaps = Set<Int>()
var gapGeometry: [Int: String] = [:]
var verifiedWindows = Set<Int>()
var officePIDs = Set<Int32>(), automationPIDs = Set<Int32>()
var deliveredInput = 0, unknownTarget = 0, tapInterrupted = false
// Inspect delivery metadata only. The witness never reads key codes or typed text.
let inputMask = inputTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
let inputTap = CGPreflightListenEventAccess() ? CGEvent.tapCreate(
    tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
    eventsOfInterest: inputMask, callback: { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapInterrupted = true
        } else {
            let target = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
            let source = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID))
            if target <= 0 { unknownTarget += 1 }
            if officePIDs.contains(target) && !automationPIDs.contains(source) { deliveredInput += 1 }
        }
        return Unmanaged.passUnretained(event)
    }, userInfo: nil) : nil
if let inputTap {
    CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, inputTap, 0), .commonModes)
}
var notificationPID: pid_t?
var windowObserver: AXObserver?
var notifiedSheets = 0, notifiedDialogs = 0

// WindowServer can still enumerate windows while the editor's main thread is busy.
func visibleWindows(_ pid: pid_t) -> [[String: Any]]? {
    guard let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    return all.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }
}

func frame(_ window: AXUIElement) -> CGRect? {
    var point = CGPoint.zero, size = CGSize.zero
    guard let p = value(window, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
          let s = value(window, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &point),
          AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: point, size: size)
}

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
    let counts = inputCounts()
    let count = zip(counts, lastInput).reduce(0) { $0 + Int($1.0 &- $1.1) }
    let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
    if count > 0 {
        // Record only aggregate counts. Frontmost context is not proof of the event recipient.
        if let frontmost, frontmost == lastFrontmost {
            if officeIDs.contains(frontmost) || frontmost == "local.office-resume.app" { officeInput += count }
            else { otherInput += count }
        } else { ambiguousInput += count }
    }
    lastInput = counts
    lastFrontmost = frontmost
    var modal = false
    if let process = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
        officePIDs.insert(process.processIdentifier)
        let visible = visibleWindows(process.processIdentifier)
        let before = unreadable
        let app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if process.processIdentifier != notificationPID {
            if let old = windowObserver {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(old), .commonModes)
            }
            notificationPID = process.processIdentifier
            windowObserver = nil
            automationPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "local.office-resume.app").map(\.processIdentifier))
            if AXObserverCreate(process.processIdentifier, { _, element, notification, _ in
                if notification as String == kAXSheetCreatedNotification { notifiedSheets += 1 }
                else if isDialog(element) { notifiedDialogs += 1 }
            }, &windowObserver) == .success, let observer = windowObserver {
                for notification in [kAXWindowCreatedNotification, kAXSheetCreatedNotification] {
                    _ = AXObserverAddNotification(observer, app, notification as CFString, nil)
                }
                CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .commonModes)
            }
        }
        if let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] {
            observationsByProcess[process.processIdentifier, default: 0] += 1
            for window in windows {
                if isDialog(window) { modal = true }
                if let children = value(window, kAXChildrenAttribute) as? [AXUIElement] {
                    if children.contains(where: isDialog) { modal = true }
                    if !modal, let rect = frame(window),
                       value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole {
                        let title = value(window, kAXTitleAttribute) as? String
                        let matched = (visible ?? []).filter {
                            guard $0[kCGWindowLayer as String] as? Int == 0,
                                  let bounds = $0[kCGWindowBounds as String] as? NSDictionary,
                                  let cg = CGRect(dictionaryRepresentation: bounds) else { return false }
                            guard rect.equalTo(cg) else { return false }
                            if let title, let name = $0[kCGWindowName as String] as? String, !name.isEmpty {
                                return name == title
                            }
                            return true
                        }
                        if matched.count == 1, let id = matched[0][kCGWindowNumber as String] as? Int {
                            verifiedWindows.insert(id)
                        }
                    }
                } else if !process.isTerminated {
                    unreadable += 1
                }
            }
        } else if !process.isTerminated {
            unreadable += 1
        }
        if unreadable > before {
            if let visible {
                for window in visible {
                    guard let number = window[kCGWindowNumber as String] as? Int else { continue }
                    visibleDuringGaps.insert(number)
                    if let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                       let rect = CGRect(dictionaryRepresentation: bounds),
                       let layer = window[kCGWindowLayer as String] as? Int {
                        gapGeometry[number] = "layer \(layer), \(Int(rect.width)) by \(Int(rect.height))"
                    }
                }
            } else { unavailableWindowLists += 1 }
        }
    }
    if modal && !visiblePrompt { promptCount += 1 }
    visiblePrompt = modal
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
}
let observedInput = officeInput + otherInput + ambiguousInput > 0
print("Observed \(host) prompt appearances: \(promptCount). Intervening keyboard or mouse input: \(observedInput).")
print("System input counts during sampling. Office or menu frontmost: \(officeInput). Other app frontmost: \(otherInput). Changed or unknown foreground: \(ambiguousInput).")
print("\(host) processes sampled: \(observationsByProcess.count). Window samples per process: \(observationsByProcess.values.sorted()). Incomplete samples: \(unreadable).")
let unknown = visibleDuringGaps.subtracting(verifiedWindows)
print("Unidentified visible windows during incomplete samples: \(unknown.count). Missing WindowServer samples: \(unavailableWindowLists).")
for id in unknown.sorted() {
    print("Unclassified window surface: \(gapGeometry[id] ?? "geometry unavailable").")
}
print("Native sheet notifications: \(notifiedSheets). Dialog notifications: \(notifiedDialogs). Input delivered to \(host): \(deliveredInput). Unknown targets: \(unknownTarget).")
let relevantInput = inputTap != nil && !tapInterrupted
    ? deliveredInput > 0 || (unknownTarget > 0 && (officeInput > 0 || ambiguousInput > 0))
    : officeInput > 0 || ambiguousInput > 0
// Input while a different app stays frontmost does not answer an Office dialog.
// Foreground transitions remain inconclusive.
exit(observationsByProcess.count == expectedProcesses && unknown.isEmpty && unavailableWindowLists == 0 &&
     promptCount == 0 && notifiedSheets == 0 && notifiedDialogs == 0 && !relevantInput ? 0 : 1)
