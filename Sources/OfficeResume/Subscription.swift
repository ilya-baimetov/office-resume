import AppKit
import CryptoKit
import Security

struct SubscriptionAccess: Codable {
    let isActive: Bool
    let plan: String
    let validUntil: Date?
    let trialEndsAt: Date?
    let lastValidatedAt: Date
    let freePass: Bool?

    func permitsUse(at now: Date) -> Bool {
        guard isActive, ["trial", "monthly", "yearly"].contains(plan), let validUntil else { return false }
        return now < validUntil && now >= lastValidatedAt.addingTimeInterval(-300)
            && now < lastValidatedAt.addingTimeInterval(24 * 60 * 60)
    }
}

@MainActor
final class Subscription {
    let required = Bundle.main.object(forInfoDictionaryKey: "OfficeResumeRequiresSubscription") as? Bool == true
    private nonisolated static let service = "local.office-resume.subscription"
    private let origin = URL(string: "https://officeresume.com")!
    private struct Credential: Codable {
        let token: String
        let access: SubscriptionAccess?
    }

    private var token: String?
    private var verifier: String?
    private var access: SubscriptionAccess?
    private var lastCheck = Date.distantPast
    private var checking = false

    var enabled: Bool { !required || (token != nil && access?.permitsUse(at: Date()) == true) }
    var signedIn: Bool { token != nil }
    var waitingForEmail: Bool { verifier != nil }
    var status: String {
        guard signedIn else { return "Sign In or Start Trial…" }
        if enabled, access?.plan == "trial", let end = access?.trialEndsAt {
            return "Trial Ends " + end.formatted(.dateTime.month().day())
        }
        if enabled, access?.freePass == true { return "Access Active" }
        return enabled ? "Subscription Active" : "Access Inactive"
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

    private func store(token: String, access: SubscriptionAccess?) throws {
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

    private func request(_ path: String, body: [String: String]? = nil,
                         authorization: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: origin.appendingPathComponent("api").appendingPathComponent(path),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        if let authorization { request.setValue("Bearer " + authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.host == origin.host,
              http.url?.scheme == "https" else { throw Failure("Office Resume could not reach its account service.") }
        return (data, http.statusCode)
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
        let downloadID = DownloadAttribution.installedID(in: officeSupportDirectory)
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
        guard required, let token, !checking,
              force || Date().timeIntervalSince(lastCheck) >= 15 * 60 else { return }
        checking = true
        lastCheck = Date()
        defer { checking = false }
        let (data, status) = try await request("entitlements/current", authorization: token)
        guard self.token == token else { return }
        if status == 401 {
            access = nil
            try signOut()
            return
        }
        guard status == 200 else { throw Failure("Subscription status is temporarily unavailable.") }
        access = try decoder().decode(SubscriptionAccess.self, from: data)
        try store(token: token, access: access)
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
        try Self.removeSavedSession()
        token = nil
        verifier = nil
        access = nil
        lastCheck = .distantPast
    }
}
