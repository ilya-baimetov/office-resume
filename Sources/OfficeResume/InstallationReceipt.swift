import Foundation

struct InstallationReceipt: Codable {
    private(set) var id = UUID()
    private var builds: [Int: Bool] = [:]
    private var downloads: Set<UUID>?

    var pending: [Int] { builds.keys.filter { builds[$0] == false }.sorted() }
    var pendingDownloads: Set<UUID> { downloads ?? [] }

    static func read(from file: URL) throws -> Self {
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Self() }
    }

    mutating func observe(_ build: Int) {
        if builds[build] == nil { builds[build] = false }
    }

    mutating func acknowledge(_ builds: [Int]) {
        for build in builds { self.builds[build] = true }
    }

    mutating func observeDownload(_ id: UUID) {
        downloads = pendingDownloads.union([id])
    }

    mutating func acknowledgeDownloads(_ ids: [UUID]) {
        downloads?.subtract(ids)
    }

    func write(to file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
