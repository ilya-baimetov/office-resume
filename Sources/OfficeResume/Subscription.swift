import AppKit
import CryptoKit
import Security

enum AccessStatus: Equatable {
    case signedOut, trial(Date?), complimentary, active, lifetime(updatesUntil: Date, includesBuild: Bool), inactive

    var title: String {
        switch self {
        case .signedOut: "Signed out"
        case .trial(let end): end.map { "Trial until " + $0.formatted(.dateTime.month().day()) } ?? "Trial"
        case .complimentary: "Complimentary"
        case .active: "Active"
        case .lifetime(_, let includesBuild): includesBuild ? "Lifetime" : "Lifetime · build outside coverage"
        case .inactive: "Inactive"
        }
    }

    var accountDetails: String {
        guard case let .lifetime(end, includesBuild) = self else { return title }
        let coverage = "Your lifetime license includes releases published through " + end.formatted() + ". Covered versions stay usable indefinitely. Updates do not renew automatically."
        return includesBuild ? coverage : coverage + "\n\nThis installed build is outside your lifetime license’s update coverage."
    }
}

enum UpdateCoverage: Equatable {
    case unrestricted, through(Date), unavailable

    func includes(_ releasedAt: Date?) -> Bool {
        switch self {
        case .unrestricted: true
        case .through(let end): releasedAt.map { $0 <= end } ?? false
        case .unavailable: false
        }
    }
}

struct SubscriptionAccess: Codable {
    let isActive: Bool
    let plan: String
    let validUntil: Date?
    let trialEndsAt: Date?
    let lastValidatedAt: Date
    let freePass: Bool?
    var updatesUntil: Date? = nil

    func updateCoverage(at now: Date) -> UpdateCoverage {
        guard isActive else { return .unavailable }
        if freePass == true || ["trial", "monthly", "yearly"].contains(plan) {
            if let validUntil, now < validUntil, now >= lastValidatedAt.addingTimeInterval(-300),
               now < lastValidatedAt.addingTimeInterval(24 * 60 * 60) { return .unrestricted }
        } else if plan != "lifetime" { return .unavailable }
        // A complimentary grant or subscription can temporarily supplement a purchased license.
        return updatesUntil.map(UpdateCoverage.through) ?? .unavailable
    }

    var unrestrictedExpiry: Date? {
        guard isActive, freePass == true || ["trial", "monthly", "yearly"].contains(plan),
              let validUntil else { return nil }
        return min(validUntil, lastValidatedAt.addingTimeInterval(24 * 60 * 60))
    }

    var endsAtPaidBillingBoundary: Bool {
        guard freePass != true, ["monthly", "yearly"].contains(plan), let validUntil else { return false }
        return validUntil == unrestrictedExpiry
    }

    func permitsUse(at now: Date, releasedAt: Date? = nil) -> Bool {
        updateCoverage(at: now).includes(releasedAt)
    }

    var earnedLicense: SubscriptionAccess? {
        guard isActive, let updatesUntil,
              freePass == true || ["trial", "monthly", "yearly", "lifetime"].contains(plan) else { return nil }
        return SubscriptionAccess(isActive: true, plan: "lifetime", validUntil: nil, trialEndsAt: nil,
                                  lastValidatedAt: lastValidatedAt, freePass: nil, updatesUntil: updatesUntil)
    }

    func status(at now: Date, releasedAt: Date? = nil) -> AccessStatus {
        let coverage = updateCoverage(at: now)
        switch coverage {
        case .unrestricted:
            if freePass == true { return .complimentary }
            return plan == "trial" ? .trial(trialEndsAt) : .active
        case .through(let end): return .lifetime(updatesUntil: end, includesBuild: coverage.includes(releasedAt))
        case .unavailable: return .inactive
        }
    }
}

@MainActor
final class Subscription {
    let required = Bundle.main.object(forInfoDictionaryKey: "OfficeResumeRequiresSubscription") as? Bool == true
    private nonisolated static let service = "local.office-resume.subscription"
    private let origin = URL(string: "https://officeresume.com")!
    private struct Credential: Codable {
        let token: String?
        let access: SubscriptionAccess?
    }

    private var token: String?
    private var verifier: String?
    private var access: SubscriptionAccess?
    private var recordingInstallation = false
    private let installationReceipt = officeSupportDirectory.appendingPathComponent("installation-receipt.json")
    private let installedBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)
    private let releaseDate = Bundle.main.object(forInfoDictionaryKey: "OfficeResumeReleaseDate") as? Date

    private var installedUpdate: DownloadAttribution.Update? {
        guard let installedBuild else { return nil }
        return DownloadAttribution.update(forBuild: installedBuild, in: officeSupportDirectory)
    }
    private var lastCheck = Date.distantPast
    private var pendingRefresh: (token: String, task: Task<Void, Error>)?

    var updateCoverage: UpdateCoverage {
        guard required else { return .unrestricted }
        return access?.updateCoverage(at: Date()) ?? .unavailable
    }
    var enabled: Bool { !required || access?.permitsUse(at: Date(), releasedAt: releaseDate) == true }
    var signedIn: Bool { token != nil }
    var accessDeadline: Date? { access?.unrestrictedExpiry }
    var endsAtPaidBillingBoundary: Bool { access?.endsAtPaidBillingBoundary == true }
    var waitingForEmail: Bool { verifier != nil }
    var status: AccessStatus {
        guard signedIn || access != nil else { return .signedOut }
        return access?.status(at: Date(), releasedAt: releaseDate) ?? .inactive
    }
    var accountDetails: String {
        let currentStatus = status
        if currentStatus == .active || currentStatus == .complimentary,
           let earned = access?.earnedLicense {
            return currentStatus.title + "\n\n" + earned.status(at: Date(), releasedAt: releaseDate).accountDetails
        }
        return currentStatus.accountDetails
    }

    private nonisolated static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: "session"]
    }

    nonisolated static func removeSavedSession() throws {
        let result = SecItemDelete(keychainQuery as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            throw Failure("The subscription session could not be removed from Keychain.")
        }
    }

    func load() {
        guard required else { return }
        if OfficeUpdates.isInstalled, let build = installedBuild,
           var receipt = try? InstallationReceipt.read(from: installationReceipt) {
            receipt.observe(build)
            if let download = DownloadAttribution.installedID(in: officeSupportDirectory) { receipt.observeDownload(download) }
            if let installedUpdate {
                receipt.observeDownload(installedUpdate.id)
                Task { await DownloadAttribution.reportInstallation(installedUpdate.id) }
            }
            try? receipt.write(to: installationReceipt)
        }
        var query = Self.keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data {
            let credential = try? JSONDecoder().decode(Credential.self, from: data)
            token = credential?.token
            access = credential?.access
        }
    }

    private func store(token: String?, access: SubscriptionAccess?) throws {
        let data = try JSONEncoder().encode(Credential(token: token, access: access))
        var insert = Self.keychainQuery
        insert[kSecValueData as String] = data
        let added = SecItemAdd(insert as CFDictionary, nil)
        let result = added == errSecDuplicateItem
            ? SecItemUpdate(Self.keychainQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary) : added
        guard result == errSecSuccess else { throw Failure("The session could not be saved in Keychain.") }
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else { throw Failure("Invalid subscription date.") }
            return date
        }
        return decoder
    }

    private func request(_ path: String, body: (any Encodable)? = nil,
                         authorization: String? = nil, method: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: origin.appendingPathComponent("api").appendingPathComponent(path),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        if let authorization { request.setValue("Bearer " + authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.host == origin.host,
              http.url?.scheme == "https" else { throw Failure("Office Resume could not reach its account service.") }
        return (data, http.statusCode)
    }

    func sendSupportReport(_ report: SupportReport, id: UUID) async throws -> UUID {
        struct Submission: Encodable {
            let incidentID: String
            let report: SupportReport
        }
        struct Receipt: Decodable { let incidentID: UUID }
        let submission = Submission(incidentID: id.uuidString.lowercased(), report: report)
        let (data, status) = try await request("support/incidents", body: submission, authorization: token)
        if status == 429 { throw Failure("Too many reports were sent. Try again later.") }
        guard status == 201, let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.incidentID == id else {
            throw Failure("The report could not be saved. Try again, or copy it for support.")
        }
        return receipt.incidentID
    }

    func start(email: String) async throws {
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw Failure("Could not start secure sign-in.")
        }
        let nonce = random.map { String(format: "%02x", $0) }.joined()
        let challenge = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
        verifier = nonce
        do {
            let (_, status) = try await request("auth/device/start", body: ["email": email, "challenge": challenge])
            if status == 400 { throw Failure("Enter a valid email address.") }
            if status == 429 { throw Failure("Wait 15 minutes before requesting another email.") }
            guard status == 202 else { throw Failure("Sign-in email is temporarily unavailable.") }
        } catch {
            if verifier == nonce { verifier = nil }
            throw error
        }
    }

    func complete(code: String) async throws {
        guard let nonce = verifier else { throw Failure("Request a new sign-in link from this Mac.") }
        var signIn = ["code": code, "verifier": nonce]
        let downloadID = DownloadAttribution.installedID(in: officeSupportDirectory) ?? installedUpdate?.id
        if let downloadID {
            signIn["downloadID"] = downloadID.uuidString.lowercased()
        }
        let (data, status) = try await request("auth/device/exchange", body: signIn)
        guard verifier == nonce else { return }
        guard status == 200 else { throw Failure("This link has expired or belongs to another sign-in.") }
        struct Session: Decodable {
            let sessionToken: String
            let downloadLinked: Bool?
        }
        let session = try JSONDecoder().decode(Session.self, from: data)
        try store(token: session.sessionToken, access: nil)
        access = nil
        token = session.sessionToken
        verifier = nil
        if let downloadID, session.downloadLinked == true {
            DownloadAttribution.clear(downloadID, in: officeSupportDirectory)
        }
        try await refresh(force: true)
    }

    func refresh(force: Bool = false) async throws {
        guard required, let token else { return }
        if let pending = pendingRefresh, pending.token == token {
            if force { try await pending.task.value }
            return
        }
        guard force || Date().timeIntervalSince(lastCheck) >= 15 * 60 else { return }
        lastCheck = Date()
        let task = Task { try await validateAccess(for: token) }
        pendingRefresh = (token, task)
        defer { if pendingRefresh?.token == token { pendingRefresh = nil } }
        try await task.value
    }

    private func validateAccess(for token: String) async throws {
        let (data, status) = try await request("entitlements/current", authorization: token)
        guard self.token == token else { return }
        if status == 401 {
            // Device sign-in expires independently of the license for previously purchased builds.
            if let earned = access?.earnedLicense {
                try store(token: nil, access: earned)
                self.token = nil
                access = earned
            } else {
                try clearSession()
            }
            return
        }
        guard status == 200 else { throw Failure("Subscription status is temporarily unavailable.") }
        access = try decoder().decode(SubscriptionAccess.self, from: data)
        try store(token: token, access: access)
        if OfficeUpdates.isInstalled { Task { await reportInstallation(authorizedBy: token) } }
    }

    private func reportInstallation(authorizedBy token: String) async {
        guard self.token == token, !recordingInstallation,
              var receipt = try? InstallationReceipt.read(from: installationReceipt) else { return }
        let builds = Array(receipt.pending.prefix(20))
        if let download = DownloadAttribution.installedID(in: officeSupportDirectory) { receipt.observeDownload(download) }
        if let installedUpdate { receipt.observeDownload(installedUpdate.id) }
        let downloads = Array(receipt.pendingDownloads.prefix(20))
        guard !builds.isEmpty || !downloads.isEmpty else { return }

        struct Report: Encodable {
            let installationID: String
            let builds: [Int]
            let downloadIDs: [String]
        }
        let report = Report(installationID: receipt.id.uuidString.lowercased(), builds: builds,
                            downloadIDs: downloads.map { $0.uuidString.lowercased() })
        recordingInstallation = true
        defer { recordingInstallation = false }
        guard let (_, status) = try? await request("installations/record", body: report, authorization: token),
              status == 204 else { return }
        receipt.acknowledge(builds)
        receipt.acknowledgeDownloads(downloads)
        try? receipt.write(to: installationReceipt)
        if let download = DownloadAttribution.installedID(in: officeSupportDirectory), downloads.contains(download) {
            DownloadAttribution.clear(download, in: officeSupportDirectory)
        }
        if let installedUpdate, downloads.contains(installedUpdate.id) {
            DownloadAttribution.clear(installedUpdate, in: officeSupportDirectory)
        }
    }

    func billingPage() async throws -> URL {
        guard let token else { throw Failure("Sign in to Office Resume first.") }
        let (data, status) = try await request("billing/entry", authorization: token)
        guard self.token == token else { throw Failure("Sign in again to open billing.") }
        struct Entry: Decodable { let url: URL }
        guard status == 200, let page = try? JSONDecoder().decode(Entry.self, from: data).url,
              page.scheme == "https", page.user == nil, page.password == nil,
              (page.host == origin.host && page.path == "/api/billing/pricing" || page.host == "billing.stripe.com") else {
            throw Failure("Billing is temporarily unavailable.")
        }
        return page
    }

    func signOut() throws {
        let oldToken = token
        try clearSession()
        if let oldToken {
            Task {
                let response = try? await request("auth/sign-out", authorization: oldToken, method: "POST")
                if response == nil || (response?.1 ?? 0) >= 500 {
                    guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                    _ = try? await request("auth/sign-out", authorization: oldToken, method: "POST")
                }
            }
        }
    }

    private func clearSession() throws {
        try Self.removeSavedSession()
        token = nil
        verifier = nil
        access = nil
        lastCheck = .distantPast
    }
}
