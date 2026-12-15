import Foundation

/// A materialised HTTP response body.
struct AirPlayDataBody: Sendable {
    static let playlistContentType = "application/vnd.apple.mpegurl"

    let data: Data
    let contentType: String
}

protocol AirPlayStreamSource: Sendable {
    var info: AirPlayHLSStreamInfo { get }
    /// Resource handed to AVPlayer, relative to the server base URL.
    var entryResource: String { get }
    /// Body for `resource`, or nil if absent; `baseURL` ends in `/` for playlists needing absolute URIs.
    func body(for resource: String, userAgent: String?, baseURL: URL) async throws -> AirPlayDataBody?
    func diagnostics() async -> AirPlayDiagnostics
    func stop() async
}
