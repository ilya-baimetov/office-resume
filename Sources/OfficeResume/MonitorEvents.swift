import AppKit
import ApplicationServices

// All callbacks and observer lifetimes are serialized on the main run loop.
@MainActor
private final class HostWindowObserver {
    let process: NSRunningApplication
    private let observer: AXObserver
    private let onChange: () -> Void
    private var watched = Set<AXUIElement>()
    private let notifications = [kAXUIElementDestroyedNotification, kAXMovedNotification,
                                 kAXResizedNotification, kAXWindowMiniaturizedNotification,
                                 kAXWindowDeminiaturizedNotification, kAXTitleChangedNotification]

    init?(process: NSRunningApplication, onChange: @escaping () -> Void) {
        var created: AXObserver?
        let status = AXObserverCreate(process.processIdentifier, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<HostWindowObserver>.fromOpaque(context).takeUnretainedValue().onChange()
            }
        }, &created)
        guard status == .success, let created else { return nil }
        observer = created
        self.process = process
        self.onChange = onChange
        let app = AXUIElementCreateApplication(process.processIdentifier)
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] {
            guard subscribe(app, name) else { return nil }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func subscribe(_ element: AXUIElement, _ name: String) -> Bool {
        // Hosts can omit notifications. The minute reconciliation covers gaps.
        let status = AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        return status == .success || status == .notificationAlreadyRegistered || status == .notificationUnsupported
    }

    func update(windows: [AXUIElement]) {
        let current = Set(windows)
        for window in watched.subtracting(current) {
            for name in notifications { AXObserverRemoveNotification(observer, window, name as CFString) }
        }
        for window in current.subtracting(watched) {
            for name in notifications { _ = subscribe(window, name) }
        }
        watched = current
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

@MainActor
final class MonitorEvents {
    static let editors: Set<Office> = [.word, .excel, .powerpoint]
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let center: NotificationCenter
    private var listeners: [NSObjectProtocol] = []
    private var hosts: [Office: HostWindowObserver] = [:]
    private var pending = Set<Office>()
    private var flush: DispatchWorkItem?
    private let fallback = DispatchSource.makeTimerSource(queue: .main)

    init(center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.center = center
        (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didWakeNotification] {
            listeners.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.didWakeNotification {
                        self?.signal(Self.editors)
                    } else if let process = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                              let id = process.bundleIdentifier, let app = Office(rawValue: id) {
                        self?.signal([app])
                    }
                }
            })
        }
        fallback.schedule(deadline: .now() + .seconds(60), repeating: .seconds(60), leeway: .seconds(3))
        fallback.setEventHandler { [weak self] in self?.signal(Self.editors) }
        fallback.resume()
        pending = Self.editors
        continuation.yield()
    }

    func signal(_ apps: Set<Office>) {
        let relevant = apps.intersection(Self.editors)
        guard !relevant.isEmpty else { return }
        pending.formUnion(relevant)
        guard flush == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.flush = nil
            self?.continuation.yield()
        }
        flush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    }

    func takePending() -> Set<Office> {
        defer { pending.removeAll() }
        return pending
    }

    func track(_ app: Office, process: NSRunningApplication?) {
        guard let process else { hosts[app] = nil; return }
        if hosts[app]?.process != process {
            hosts[app] = HostWindowObserver(process: process) { [weak self] in self?.signal([app]) }
        }
    }

    func update(_ app: Office, windows: [AXUIElement]) { hosts[app]?.update(windows: windows) }

    func confirmEmptyLater(_ app: Office) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(20)) { [weak self] in self?.signal([app]) }
    }

    func stop() {
        for listener in listeners { center.removeObserver(listener) }
        fallback.cancel()
        flush?.cancel()
        hosts.removeAll()
        continuation.finish()
    }
}
