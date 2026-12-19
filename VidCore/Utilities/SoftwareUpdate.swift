import Foundation

struct SoftwareUpdate: Equatable {
    let version: String
    let build: Int
    let notes: String
    let download: URL

    enum Failure: LocalizedError {
        case invalidRelease, server(Int), invalidBuild

        var errorDescription: String? {
            switch self {
            case .invalidRelease: "The latest release has no matching VidCore disk image."
            case .server(let status): "GitHub returned HTTP \(status). Please try again later."
            case .invalidBuild: "The installed build number is missing or invalid."
            }
        }
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
        }
        let tag_name: String
        let body: String?
        let prerelease: Bool
        let draft: Bool
        let assets: [Asset]
    }

    init(data: Data) throws {
        let release = try JSONDecoder().decode(Release.self, from: data)
        let tag = release.tag_name
        let name = "VidCore-\(tag).dmg"
        guard !release.draft, !release.prerelease,
              let match = tag.wholeMatch(of: #/([0-9]+(?:\.[0-9]+)*)-([1-9][0-9]*)/#),
              let number = Int(match.2),
              release.assets.contains(where: { $0.name == name && $0.state == "uploaded" }),
              let url = URL(string: "https://github.com/ptaru/VidCore/releases/download/\(tag)/\(name)")
        else { throw Failure.invalidRelease }
        version = String(match.1)
        build = number
        notes = release.body ?? ""
        download = url
    }

    struct Cache: Codable {
        let data: Data
        let etag: String?
    }

    static func latest(cache: Cache?, session: URLSession) async throws -> (SoftwareUpdate, Cache) {
        let endpoint = URL(string: "https://api.github.com/repos/ptaru/VidCore/releases/latest")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(cache?.etag, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 304, let cache {
            return (try SoftwareUpdate(data: cache.data), cache)
        }
        guard http.statusCode == 200 else { throw Failure.server(http.statusCode) }
        return (try SoftwareUpdate(data: data), Cache(data: data, etag: http.value(forHTTPHeaderField: "ETag")))
    }
}

struct UpdateSchedule {
    static let day: TimeInterval = 24 * 60 * 60
    let defaults: UserDefaults

    var lastCheck: Date? { defaults.object(forKey: "updates.lastCheck") as? Date }

    func due(at now: Date) -> Bool {
        guard let attempt = defaults.object(forKey: "updates.attempt") as? Date else { return true }
        return now < attempt || now.timeIntervalSince(attempt) >= Self.day
    }

    func shouldShow(_ build: Int, installed: Int, manual: Bool, now: Date) -> Bool {
        guard build > installed else { return false }
        if manual { return true }
        if defaults.integer(forKey: "updates.skipped") == build { return false }
        guard let reminder = defaults.object(forKey: "updates.reminder") as? Date else { return true }
        return now >= reminder
    }
}
