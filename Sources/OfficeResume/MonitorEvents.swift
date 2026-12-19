import AppKit
import ApplicationServices

// All callbacks and observer lifetimes are serialized on the main run loop.
@MainActor
final class HostWindowNotifications {
    private let onChange: (Bool) -> Void
    private var draftChange: DispatchWorkItem?
    init(onChange: @escaping (Bool) -> Void) { self.onChange = onChange }

    static let callback: AXObserverCallback = { _, _, notification, context in
        guard let context else { return }
        MainActor.assumeIsolated {
            let handler = Unmanaged<HostWindowNotifications>.fromOpaque(context).takeUnretainedValue()
            let name = notification as String
            if name == kAXValueChangedNotification || name == kAXFocusedUIElementChangedNotification {
                handler.scheduleDraftChange()
            } else {
                handler.onChange(name == kAXWindowCreatedNotification)
            }
        }
    }

    private func scheduleDraftChange() {
        draftChange?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange(false) }
        draftChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(750), execute: work)
    }

    deinit { draftChange?.cancel() }
}

@MainActor
private final class HostWindowObserver {
    let process: NSRunningApplication
    private let observer: AXObserver
    private let handler: HostWindowNotifications
    private var watched = Set<AXUIElement>()
    private var watchedDraftFields = Set<AXUIElement>()
    private let notifications = [kAXUIElementDestroyedNotification, kAXMovedNotification,
                                 kAXResizedNotification, kAXWindowMiniaturizedNotification,
                                 kAXWindowDeminiaturizedNotification, kAXTitleChangedNotification]

    init?(process: NSRunningApplication, handler: HostWindowNotifications) {
        var created: AXObserver?
        let status = AXObserverCreate(process.processIdentifier, HostWindowNotifications.callback, &created)
        guard status == .success, let created else { return nil }
        observer = created
        self.process = process
        self.handler = handler
        let app = AXUIElementCreateApplication(process.processIdentifier)
        var appNotifications = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification]
        if process.bundleIdentifier == Office.outlook.rawValue {
            appNotifications.append(kAXFocusedUIElementChangedNotification)
        }
        for name in appNotifications {
            guard subscribe(app, name) else { return nil }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func subscribe(_ element: AXUIElement, _ name: String) -> Bool {
        // Some Office builds omit individual notifications. Workspace activation
        // and the host's other subscriptions still provide event-driven checks.
        let status = AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(handler).toOpaque())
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
        if process.bundleIdentifier == Office.outlook.rawValue {
            let fields = Set(windows.flatMap(outlookDraftFields))
            for field in watchedDraftFields.subtracting(fields) {
                AXObserverRemoveNotification(observer, field, kAXValueChangedNotification as CFString)
            }
            for field in fields.subtracting(watchedDraftFields) {
                _ = subscribe(field, kAXValueChangedNotification)
            }
            watchedDraftFields = fields
        }
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

/// Operation-scoped notifications for a batch open. There is one deadline
/// per confirmation and no repeating timer.
@MainActor
final class EditorWindowArrival {
    private var observer: HostWindowObserver?
    private var continuation: AsyncStream<Void>.Continuation?
    private var expiry: DispatchWorkItem?
    private var confirmation: UUID?

    init(process: NSRunningApplication) {
        observer = HostWindowObserver(process: process, handler: HostWindowNotifications { [weak self] _ in
            self?.continuation?.yield()
        })
    }

    private func beginConfirmation(timeout: DispatchTimeInterval = .seconds(2)) -> (UUID, AsyncStream<Void>) {
        continuation?.finish()
        expiry?.cancel()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        let expiry = DispatchWorkItem { continuation.finish() }
        self.expiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: expiry)
        let token = UUID()
        confirmation = token
        return (token, stream)
    }

    private func endConfirmation(_ token: UUID) {
        guard confirmation == token else { return }
        expiry?.cancel()
        continuation?.finish()
        continuation = nil
        expiry = nil
        confirmation = nil
    }

    func waitForChange(timeout: DispatchTimeInterval) async throws {
        let (token, stream) = beginConfirmation(timeout: timeout)
        defer { endConfirmation(token) }
        for await _ in stream { break }
        try Task.checkCancellation()
    }

    nonisolated func observe<T>(_ read: () throws -> T, until ready: (T) -> Bool) async throws -> T {
        let (token, stream) = await beginConfirmation()
        defer { Task { @MainActor in self.endConfirmation(token) } }
        return try await readOnOfficeEvents(stream, read: read, until: ready)
    }
}

func readOnOfficeEvents<T>(_ events: AsyncStream<Void>, read: () throws -> T, until ready: (T) -> Bool) async throws -> T {
    try Task.checkCancellation()
    let initial = try read()
    if ready(initial) { return initial }
    for await _ in events {
        try Task.checkCancellation()
        let updated = try read()
        if ready(updated) { return updated }
    }
    try Task.checkCancellation()
    return try read()
}

@MainActor
final class MonitorEvents {
    static let observedApps = Set(Office.allCases)
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let center: NotificationCenter
    private var listeners: [NSObjectProtocol] = []
    private var displayListener: NSObjectProtocol?
    private(set) var displayTopology = EditorDisplayTopology.current()
    private var hosts: [Office: HostWindowObserver] = [:]
    private var pending = Set<Office>()
    private var flush: DispatchWorkItem?
    var hasPendingLayoutFlush: Bool { flush != nil }

    init(center: NotificationCenter = NSWorkspace.shared.notificationCenter,
         runningApplication: (Office) -> NSRunningApplication? = { $0.running }) {
        self.center = center
        (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        displayListener = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayTopology = EditorDisplayTopology.current() }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.didWakeNotification] {
            listeners.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.didWakeNotification {
                        self?.displayTopology = EditorDisplayTopology.current()
                        self?.signal(Self.observedApps)
                    } else if let process = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                              let id = process.bundleIdentifier, let app = Office(rawValue: id) {
                        if name != NSWorkspace.didTerminateApplicationNotification {
                            self?.observe(app, process: process)
                        }
                        let immediate = name == NSWorkspace.didLaunchApplicationNotification
                            || name == NSWorkspace.didTerminateApplicationNotification
                        self?.signal([app], immediate: immediate)
                    }
                }
            })
        }
        // Attach every host before an inventory or restore for one host can delay the others.
        for app in Office.allCases {
            if let process = runningApplication(app) { observe(app, process: process) }
        }
        pending = Self.observedApps
        continuation.yield()
    }

    func signal(_ apps: Set<Office>, immediate: Bool = false) {
        guard !apps.isEmpty else { return }
        pending.formUnion(apps)
        if immediate {
            flush?.cancel()
            flush = nil
            continuation.yield()
            return
        }
        guard !hasPendingLayoutFlush else { return }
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

    // Launch Services can temporarily omit an app during activation. Keep observing
    // the known process until it actually exits or a different process replaces it.
    func process(for app: Office) -> NSRunningApplication? {
        let discovered = app.running
        let retained = hosts[app]?.process
        guard let process = [discovered, retained].compactMap({ $0 }).first(where: { !$0.isTerminated }) else {
            hosts[app] = nil
            return nil
        }
        observe(app, process: process)
        return process
    }

    private func observe(_ app: Office, process: NSRunningApplication) {
        guard !process.isTerminated, hosts[app]?.process.processIdentifier != process.processIdentifier else { return }
        hosts[app] = HostWindowObserver(process: process, handler: notificationHandler(for: app))
    }

    func notificationHandler(for app: Office) -> HostWindowNotifications {
        HostWindowNotifications { [weak self] immediate in
            self?.signal([app], immediate: immediate)
        }
    }

    func update(_ app: Office, windows: [AXUIElement]) { hosts[app]?.update(windows: windows) }

    func confirmEmptyLater(_ app: Office) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(20)) { [weak self] in self?.signal([app]) }
    }

    func stop() {
        for listener in listeners { center.removeObserver(listener) }
        if let displayListener { NotificationCenter.default.removeObserver(displayListener) }
        flush?.cancel()
        hosts.removeAll()
        continuation.finish()
    }
}
