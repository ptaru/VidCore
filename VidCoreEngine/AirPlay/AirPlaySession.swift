import Foundation
import os

public actor AirPlaySession {
    private static let logger = Logger(subsystem: "com.player", category: "AirPlaySession")
    private let configuration: AirPlayStreamConfiguration
    private var source: AirPlayHLSStream?
    private var server: AirPlayHTTPServer?
    /// The session this one replaces, until its stream is built.
    private var previous: AirPlaySession?

    /// `previous` (still serving) shares its video renditions when the new configuration leaves video unchanged.
    public init(configuration: AirPlayStreamConfiguration, reusing previous: AirPlaySession? = nil) {
        self.configuration = configuration
        self.previous = previous
    }

    var hlsStream: AirPlayHLSStream? { source }

    public var isStreamCopy: Bool {
        source?.info.isStreamCopy ?? false
    }

    public var streamInfo: AirPlayHLSStreamInfo? { source?.info }

    var seekCount: Int {
        get async { await diagnostics()?.segments?.seekCount ?? 0 }
    }

    /// Nil until the session has started.
    public func diagnostics() async -> AirPlayDiagnostics? {
        await source?.diagnostics()
    }

    /// Prepares the stream and starts serving it, returning AVPlayer's URL; restarting reuses the stream.
    /// `fallsBackToLoopback` serves on 127.0.0.1 when there is no LAN address.
    public func start(
        initialTime: Double = 0, loopbackOnly: Bool = false, fallsBackToLoopback: Bool = false
    ) async throws -> URL {
        await server?.stop()
        let source: AirPlayHLSStream
        if let existing = self.source {
            source = existing
        } else {
            let replaced = previous
            previous = nil
            let reused = await replaced?.hlsStream
            source = try await AirPlayHLSStream.make(configuration: configuration, initialTime: initialTime, reusing: reused)
            self.source = source
        }
        let http = AirPlayHTTPServer(source: source)
        server = http
        do {
            if !loopbackOnly {
                do {
                    return try await http.start(loopbackOnly: false)
                } catch AirPlayHTTPServer.Failure.noLANAddress where fallsBackToLoopback {
                    Self.logger.info("AirPlay has no LAN address; serving on loopback")
                }
            }
            return try await http.start(loopbackOnly: true)
        } catch {
            await stop()
            throw error
        }
    }

    /// Stops serving and drops the source (it cannot serve again); `start` without `stop` keeps it.
    public func stop() async {
        let server = self.server
        self.server = nil
        let source = self.source
        self.source = nil
        await server?.stop()
        await source?.stop()
    }
}
