import AppKit
import Sparkle

@MainActor
final class OfficeUpdates: NSObject, SPUUpdaterDelegate {
    private enum Request {
        case check
        case install(build: String)
    }

    private var updater: SPUUpdater?
    private var onChange: (() -> Void)?
    private var supportLog: SupportLog?
    private var availableBuild: String?
    private var request: Request?
    private(set) var approvedInstall = false

    var available: Bool { availableBuild != nil }
    var interactive: Bool { request != nil }
    var installing: Bool {
        if case .install = request { return true }
        return false
    }

    static var isInstalled: Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expected = home.appendingPathComponent("Applications/Office Resume.app", isDirectory: true)
        return Bundle.main.bundleURL.standardizedFileURL.path == expected.standardizedFileURL.path
    }

    var configured: Bool { updater != nil }
    var canCheck: Bool { updater?.canCheckForUpdates == true && updater?.sessionInProgress == false }

    func start(supportLog: SupportLog? = nil, onChange: @escaping () -> Void) {
        let bundle = Bundle.main
        let bundleURL = bundle.bundleURL
        let files = FileManager.default
        guard Self.isInstalled, bundle.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              files.isWritableFile(atPath: bundleURL.path),
              files.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path) else { return }
        let driver = OfficeUpdateDriver(hostBundle: bundle, delegate: nil)
        driver.updates = self
        self.supportLog = supportLog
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
        let canInstall = !item.isInformationOnlyUpdate && !item.isMajorUpgrade
        availableBuild = canInstall ? item.versionString : nil
        // The menu click authorizes the offered build, including when Sparkle checks the feed again.
        if userInitiated, canInstall, case .install(let build) = request, build == item.versionString {
            approvedInstall = true
            Task { await supportLog?.record(.update, .install, .started) }
            return .install
        }
        if userInitiated, !canInstall, case .check = request { return nil }
        return .dismiss
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let failure = error as NSError?
        let noUpdate = failure?.domain == SUSparkleErrorDomain && failure?.code == Int(SUError.noUpdateError.rawValue)
        if noUpdate {
            availableBuild = nil
        }
        let stage: SupportStage = approvedInstall ? .install : .check
        let result: SupportOutcome = error == nil || (noUpdate && !installing) ? .succeeded : .failed
        Task { await supportLog?.record(.update, stage, result, error: result == .failed ? error : nil) }
        request = nil
        approvedInstall = false
        onChange?()
    }
}

@MainActor
private final class OfficeUpdateDriver: SPUStandardUserDriver {
    weak var updates: OfficeUpdates?

    override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        if updates?.installing != true { super.showUserInitiatedUpdateCheck(cancellation: cancellation) }
    }

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if let choice = updates?.choice(for: item, userInitiated: state.userInitiated) {
            reply(choice)
        } else {
            super.showUpdateFound(with: item, state: state, reply: reply)
        }
    }

    override func showDownloadInitiated(cancellation: @escaping () -> Void) {
        if updates?.approvedInstall != true { super.showDownloadInitiated(cancellation: cancellation) }
    }

    override func showDownloadDidStartExtractingUpdate() {
        if updates?.approvedInstall != true { super.showDownloadDidStartExtractingUpdate() }
    }

    override func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        if updates?.approvedInstall == true { return .install }
        return await super.showReadyToInstallAndRelaunch()
    }
}
