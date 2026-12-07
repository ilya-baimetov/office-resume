import Darwin
import Foundation

enum DownloadAttribution {
    struct Update: Codable {
        let id: UUID
        let build: Int
    }

    private static func receipt(in root: URL) -> URL {
        root.appendingPathComponent("download-id")
    }

    private static func updateReceipt(in root: URL) -> URL {
        root.appendingPathComponent("update-download.json")
    }

    static func update(forBuild build: Int, in root: URL) -> Update? {
        let url = updateReceipt(in: root)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink == false,
              let size = values?.fileSize, size <= 128, let data = try? Data(contentsOf: url),
              let update = try? JSONDecoder().decode(Update.self, from: data), update.build == build else { return nil }
        return update
    }

    static func save(_ update: Update, in root: URL) throws {
        try JSONEncoder().encode(update).write(to: updateReceipt(in: root), options: .atomic)
    }

    static func clear(_ update: Update, in root: URL) {
        guard self.update(forBuild: update.build, in: root)?.id == update.id else { return }
        try? FileManager.default.removeItem(at: updateReceipt(in: root))
    }

    static func installedID(in root: URL) -> UUID? {
        let url = receipt(in: root)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink == false, values?.fileSize == 36,
              let value = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return UUID(uuidString: value)
    }

    static func save(_ id: UUID, in root: URL) throws {
        try Data(id.uuidString.lowercased().utf8).write(to: receipt(in: root), options: .atomic)
    }

    static func clear(_ id: UUID, in root: URL) {
        guard installedID(in: root) == id else { return }
        try? FileManager.default.removeItem(at: receipt(in: root))
    }

    static func diskImage(forVolume volume: URL, diskImages: Data) -> URL? {
        guard let plist = try? PropertyListSerialization.propertyList(from: diskImages, format: nil),
              let root = plist as? [String: Any], let images = root["images"] as? [[String: Any]] else { return nil }

        let volumePath = volume.resolvingSymlinksInPath().path
        for image in images {
            guard let path = image["image-path"] as? String,
                  let entities = image["system-entities"] as? [[String: Any]],
                  entities.contains(where: { entity in
                      guard let mount = entity["mount-point"] as? String else { return false }
                      return URL(fileURLWithPath: mount).resolvingSymlinksInPath().path == volumePath
                  }) else { continue }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func id(fromDownloadMetadata metadata: Data) -> UUID? {
        guard let plist = try? PropertyListSerialization.propertyList(from: metadata, format: nil),
              let sources = plist as? [String] else { return nil }
        for source in sources {
            guard let url = URLComponents(string: source), url.scheme == "https",
                  url.host == "officeresume.com" || url.host == "www.officeresume.com",
                  url.path == "/downloads/Office-Resume.dmg", url.user == nil, url.password == nil,
                  let value = url.queryItems?.first(where: { $0.name == "download_id" })?.value,
                  let id = UUID(uuidString: value) else { continue }
            return id
        }
        return nil
    }

    static func id(forDiskImage image: URL) -> UUID? {
        let attribute = "com.apple.metadata:kMDItemWhereFroms"
        let length = getxattr(image.path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard (1...16_384).contains(length) else { return nil }
        var metadata = Data(count: length)
        let bytesRead = metadata.withUnsafeMutableBytes {
            getxattr(image.path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard bytesRead == length else { return nil }
        return id(fromDownloadMetadata: metadata)
    }

    static func reportInstallation(_ id: UUID) async {
        var request = URLRequest(url: URL(string: "https://officeresume.com/api/downloads/installed")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["downloadID": id.uuidString.lowercased()])

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        _ = try? await session.data(for: request)
    }
}
