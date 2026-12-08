import AppKit
import Sparkle

@MainActor
final class OfficeUpdates: NSObject, SPUUpdaterDelegate {
    static let downloadTitle = "Download Update"

    private enum Request {
        case check
        case install(build: String)
    }

    private var updater: SPUUpdater?
    private var onChange: (() -> Void)?
    private var supportLog: SupportLog?
    private var coverage: () -> UpdateCoverage = { .unavailable }
    private var offeredItem: SUAppcastItem?
    private var availableBuild: String? {
        guard let item = offeredItem, coverage().includes(item.date),
              !item.isInformationOnlyUpdate, !item.isMajorUpgrade else { return nil }
        return item.versionString
    }
    fileprivate var offeredItemIsCovered: Bool {
        guard let offeredItem else { return false }
        return coverage().includes(offeredItem.date)
    }
    private var request: Request?
    private var approvedBuilds: UpdateBuilds?
    private(set) var approvedInstall = false

    var available: Bool { availableBuild != nil }
    var interactive: Bool { request != nil }
    var installing: Bool { requestedBuild != nil }

    private var requestedBuild: String? {
        if case .install(let build) = request { return build }
        return nil
    }

    static var isInstalled: Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expected = home.appendingPathComponent("Applications/Office Resume.app", isDirectory: true)
        return Bundle.main.bundleURL.standardizedFileURL.path == expected.standardizedFileURL.path
    }

    var configured: Bool { updater != nil }
    var canCheck: Bool { updater?.canCheckForUpdates == true && updater?.sessionInProgress == false }

    func start(supportLog: SupportLog? = nil, coverage: @escaping () -> UpdateCoverage, onChange: @escaping () -> Void) {
        let bundle = Bundle.main
        let bundleURL = bundle.bundleURL
        let files = FileManager.default
        guard Self.isInstalled, bundle.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              files.isWritableFile(atPath: bundleURL.path),
              files.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path) else { return }
        let driver = OfficeUpdateDriver(hostBundle: bundle, delegate: nil)
        driver.updates = self
        self.supportLog = supportLog
        self.coverage = coverage
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
        do {
            try updater.start()
            self.onChange = onChange
            self.updater = updater
        } catch {
            Task { await supportLog?.record(.update, .start, .failed, error: error) }
            NSLog("Office Resume could not start its updater: %@", error.localizedDescription)
        }
    }

    static func bestUpdate(in items: [SUAppcastItem], coverage: UpdateCoverage) -> SUAppcastItem? {
        // nil lets Sparkle choose normally. Its empty sentinel explicitly excludes every item.
        if coverage == .unrestricted { return nil }
        var best: SUAppcastItem?
        var highestBuild = 0
        for item in items where coverage.includes(item.date) {
            if let build = Int(item.versionString), build > highestBuild {
                best = item
                highestBuild = build
            }
        }
        return best ?? SUAppcastItem.empty()
    }

    func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        Self.bestUpdate(in: appcast.items, coverage: coverage())
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "officeresume.com", parts.port == nil,
              parts.path.hasPrefix("/updates/OfficeResume-"), parts.path.hasSuffix(".zip"),
              parts.user == nil, parts.password == nil, let build = Int(item.versionString) else { return }
        let receipt = DownloadAttribution.Update(id: UUID(), build: build)
        try? DownloadAttribution.save(receipt, in: officeSupportDirectory)
        var query = parts.queryItems ?? []
        query.removeAll { $0.name == "download_id" }
        query.append(URLQueryItem(name: "download_id", value: receipt.id.uuidString.lowercased()))
        parts.queryItems = query
        request.url = parts.url ?? url
    }

    func check() {
        guard let updater, canCheck, !interactive else { return }
        request = availableBuild.map { .install(build: $0) } ?? .check
        onChange?()
        updater.checkForUpdates()
    }

    fileprivate func choice(for item: SUAppcastItem, userInitiated: Bool) -> SPUUserUpdateChoice? {
        offeredItem = item
        guard offeredItemIsCovered else { return .skip }
        let canInstall = !item.isInformationOnlyUpdate && !item.isMajorUpgrade
        if userInitiated, canInstall, request != nil {
            let build = item.versionString
            // A click on Download Update already authorizes the build that was offered.
            if requestedBuild != build {
                onChange?()
                let alert = NSAlert()
                alert.messageText = "Update available"
                alert.informativeText = "Office Resume \(item.displayVersionString) (build \(build))\n\nOffice Resume will restart after installing the update."
                alert.addButton(withTitle: Self.downloadTitle)
                alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { return .dismiss }
                guard offeredItemIsCovered else { return .skip }
            }
            request = .install(build: build)
            approvedInstall = true
            if let source = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init),
               let target = Int(build), source > 0, source < target {
                approvedBuilds = UpdateBuilds(previous: source, target: target)
            }
            let builds = approvedBuilds
            Task { await supportLog?.record(.update, .install, .started, updateBuilds: builds) }
            onChange?()
            return .install
        }
        if userInitiated, !canInstall, case .check = request { return nil }
        return .dismiss
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        guard let approvedBuilds, Int(item.versionString) == approvedBuilds.target else { return }
        supportLog?.expectRelaunch(approvedBuilds)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let failure = error as NSError?
        let noUpdate = failure?.domain == SUSparkleErrorDomain && failure?.code == Int(SUError.noUpdateError.rawValue)
        if noUpdate {
            offeredItem = nil
        }
        if approvedInstall {
            if let error {
                let builds = approvedBuilds
                Task {
                    if let builds { await supportLog?.recordInstallFailure(builds, error: error) }
                    else { await supportLog?.record(.update, .install, .failed, error: error) }
                }
            }
        } else {
            let result: SupportOutcome = error == nil || (noUpdate && !installing) ? .succeeded : .failed
            Task { await supportLog?.record(.update, .check, result, error: result == .failed ? error : nil) }
        }
        request = nil
        approvedInstall = false
        approvedBuilds = nil
        onChange?()
    }
}

@MainActor
private final class OfficeUpdateDriver: SPUStandardUserDriver {
    weak var updates: OfficeUpdates?

    override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        // The menu already shows that a check is in progress.
    }

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if let choice = updates?.choice(for: item, userInitiated: state.userInitiated) {
            reply(choice)
        } else {
            super.showUpdateFound(with: item, state: state, reply: reply)
        }
    }

    override func showUpdateNotFoundWithError(_ error: any Error) async {
        let value = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber
        let reason = value.flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        let alert = NSAlert()
        alert.messageText = reason == .onLatestVersion || reason == .onNewerThanLatestVersion
            ? "Office Resume is up to date" : "No compatible update available"
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            alert.informativeText = "Installed version \(version) (build \(build))"
        }
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    override func showDownloadInitiated(cancellation: @escaping () -> Void) {
        if updates?.approvedInstall != true { super.showDownloadInitiated(cancellation: cancellation) }
    }

    override func showDownloadDidStartExtractingUpdate() {
        if updates?.approvedInstall != true { super.showDownloadDidStartExtractingUpdate() }
    }

    override func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        guard updates?.offeredItemIsCovered == true else { return .skip }
        if updates?.approvedInstall == true { return .install }
        let choice = await super.showReadyToInstallAndRelaunch()
        return updates?.offeredItemIsCovered == true ? choice : .skip
    }
}
