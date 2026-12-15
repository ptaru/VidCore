// Lightweight Network.framework HTTP/1.1 server for one AirPlay source: Range (206) support and keep-alive for AVPlayer.

import Darwin
import Foundation
import Network
import os

actor AirPlayHTTPServer {
    private static let logger = Logger(subsystem: "com.player", category: "AirPlayHTTP")

    enum Failure: LocalizedError {
        case noLANAddress
        case listenerFailed(String)

        var errorDescription: String? {
            switch self {
            case .noLANAddress: "No active local network interface was found for AirPlay."
            case .listenerFailed(let message): "Could not start the AirPlay HTTP server: \(message)"
            }
        }
    }

    private let source: any AirPlayStreamSource
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var baseURL: URL?
    private var listener: NWListener?
    /// Connections from other hosts are refused as well as unreachable.
    private var loopbackOnly = false
    private let queue = DispatchQueue(label: "com.player.AirPlayHTTPServer", qos: .userInitiated)
    /// Connections being served, cancelled when the server stops.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private static let idleTimeout: DispatchTimeInterval = .seconds(30)

    init(source: any AirPlayStreamSource) {
        self.source = source
    }

    func start(loopbackOnly: Bool = false) async throws -> URL {
        let host: String
        if loopbackOnly {
            host = "127.0.0.1"
        } else if let lan = Self.primaryLANIPv4Address() {
            host = lan
        } else {
            throw Failure.noLANAddress
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        if loopbackOnly {
            // Bound to IPv4 loopback so no other interface reaches it; port .any lets the system choose.
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: params)
        } else {
            listener = try NWListener(using: params, on: .any)
        }
        self.listener = listener
        self.loopbackOnly = loopbackOnly

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func resume(_ result: Result<UInt16, Error>) {
                let first = resumed.withLock { flag -> Bool in
                    defer { flag = true }
                    return !flag
                }
                if first { continuation.resume(with: result) }
            }
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port?.rawValue, port > 0 {
                        resume(.success(port))
                    } else {
                        resume(.failure(Failure.listenerFailed("No port assigned")))
                    }
                case .failed(let error):
                    resume(.failure(Failure.listenerFailed(error.localizedDescription)))
                case .cancelled:
                    resume(.failure(CancellationError()))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { await self?.accept(connection) }
            }
            listener.start(queue: queue)
        }

        guard let base = URL(string: "http://\(host):\(port)/\(token)/") else {
            throw Failure.listenerFailed("Invalid server URL")
        }
        baseURL = base
        return base.appendingPathComponent(source.entryResource)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func forget(_ id: ObjectIdentifier) {
        connections[id] = nil
    }

    private func accept(_ connection: NWConnection) {
        guard let baseURL, listener != nil, !loopbackOnly || Self.isLoopback(connection.endpoint) else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        let source = self.source
        let prefix = "/\(token)/"
        let queue = self.queue

        let serveTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                serveTask.withLock { $0?.cancel() }
                Task { await self?.forget(id) }
            default:
                break
            }
        }
        connection.start(queue: queue)

        let task = Task {
            await Self.serve(connection, source: source, baseURL: baseURL, prefix: prefix, queue: queue)
        }
        serveTask.withLock { $0 = task }
    }

    /// Answers requests on `connection` one at a time until closed, failed or idle; runs off the actor so connections proceed independently.
    @concurrent private nonisolated static func serve(
        _ connection: NWConnection, source: any AirPlayStreamSource, baseURL: URL, prefix: String, queue: DispatchQueue
    ) async {
        // The connection's one outstanding receive (left open while a body is produced); only one is ever outstanding.
        var pendingRead: Task<Received, Never>?
        // Received but unparsed bytes: start of the next pipelined request.
        var unread = Data()
        var peerClosed = false
        while !Task.isCancelled {
            let idle = DispatchWorkItem { connection.cancel() }
            queue.asyncAfter(deadline: .now() + idleTimeout, execute: idle)
            let rawRequest = await readHTTPRequest(
                on: connection, pending: &pendingRead, unread: &unread, closed: &peerClosed)
            idle.cancel()
            guard let rawRequest else {
                connection.cancel()
                return
            }
            guard let request = parseRequest(rawRequest) else {
                sendStatus("400 Bad Request", on: connection)
                return
            }
            guard request.path.hasPrefix(prefix) else {
                logger.info("AirPlay HTTP \(request.method, privacy: .public) \(request.path, privacy: .public) -> 404")
                sendStatus("404 Not Found", on: connection)
                return
            }
            let resource = String(request.path.dropFirst(prefix.count))
            do {
                // Clients cancel by closing the connection (as AVPlayer does on seek); watch during body production
                // so an abandoned segment stops holding up the current one.
                let produce = Task {
                    try await source.body(for: resource, userAgent: request.userAgent, baseURL: baseURL)
                }
                let outstanding = pendingRead
                let watch = Task {
                    let received = if let outstanding { await outstanding.value } else { await receive(on: connection) }
                    if received.closed { produce.cancel() }
                    return received
                }
                pendingRead = watch
                let produced = await withTaskCancellationHandler {
                    await produce.result
                } onCancel: {
                    produce.cancel()
                }
                guard let body = try produced.get() else {
                    logger.info("AirPlay HTTP \(request.method, privacy: .public) \(resource, privacy: .public) -> 404")
                    sendStatus("404 Not Found", on: connection)
                    return
                }
                try Task.checkCancellation()
                let (sent, encoding) = encoded(body, for: request)
                guard await sendBody(sent, resource: resource, request: request, contentEncoding: encoding, on: connection),
                      request.keepsAlive else {
                    connection.cancel()
                    return
                }
            } catch is CancellationError {
                connection.cancel()
                return
            } catch {
                logger.error("AirPlay HTTP \(request.method, privacy: .public) \(resource, privacy: .public) -> 500: \(error.localizedDescription, privacy: .public)")
                sendStatus("500 Internal Server Error", on: connection)
                return
            }
        }
    }

    // MARK: - HTTP Parsing & Writing

    private struct ParsedRequest: Sendable {
        let method: String
        let isHead: Bool
        let path: String
        let range: String?
        let userAgent: String?
        let acceptEncoding: String?
        /// HTTP/1.1 without `Connection: close`.
        let keepsAlive: Bool
    }

    struct Received: Sendable {
        let data: Data?
        /// The peer closed its side, or the connection failed.
        let closed: Bool
    }

    private nonisolated static func receive(on connection: NWConnection) async -> Received {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                continuation.resume(returning: Received(data: data, closed: isComplete || error != nil))
            }
        }
    }

    nonisolated static let maximumRequestHead = 65_536

    /// Takes the next request head from `unread` (bytes after it stay for the next request), reusing `pending` before receiving.
    /// GET/HEAD carry no body, so a request ends at its blank line; nil on early close or oversized head.
    nonisolated static func readHTTPRequest(
        on connection: NWConnection, pending: inout Task<Received, Never>?, unread: inout Data, closed: inout Bool
    ) async -> Data? {
        await nextRequestHead(unread: &unread, closed: &closed) {
            if let first = pending {
                pending = nil
                return await first.value
            }
            return await receive(on: connection)
        }
    }

    /// `readHTTPRequest` over any source of received bytes, for tests.
    nonisolated static func nextRequestHead(
        unread: inout Data, closed: inout Bool, receive: () async -> Received
    ) async -> Data? {
        let terminator = Data("\r\n\r\n".utf8)
        var searchFrom = unread.startIndex
        while true {
            if let end = unread.range(of: terminator, in: searchFrom..<unread.endIndex)?.upperBound {
                guard end - unread.startIndex <= maximumRequestHead else { return nil }
                let head = Data(unread[unread.startIndex..<end])
                unread = Data(unread[end...])
                return head
            }
            // A partial head at the end of the stream is not a request.
            guard unread.count <= maximumRequestHead, !closed else { return nil }
            let received = await receive()
            // Only the new bytes and the three before them can complete the terminator.
            searchFrom = max(unread.startIndex, unread.endIndex - 3)
            if let data = received.data { unread.append(data) }
            if received.closed { closed = true }
        }
    }

    private nonisolated static func parseRequest(_ data: Data) -> ParsedRequest? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else { return nil }
        let rawTarget = String(parts[1])
        let resolvedPath: String
        if rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://"),
           let parsedURL = URL(string: rawTarget) {
            resolvedPath = parsedURL.path
        } else {
            resolvedPath = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget
        }
        var range: String?
        var userAgent: String?
        var acceptEncoding: String?
        var keepsAlive = parts.count >= 3 && parts[2] == "HTTP/1.1"
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("transfer-encoding:") {
                // A body would be read as the next request: refused, and the connection closed.
                return nil
            } else if lower.hasPrefix("content-length:") {
                guard Int(lower.dropFirst(15).trimmingCharacters(in: .whitespaces)) == 0 else { return nil }
            } else if lower.hasPrefix("range:") {
                range = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("user-agent:") {
                userAgent = line.dropFirst(11).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("accept-encoding:") {
                acceptEncoding = line.dropFirst(16).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("connection:") {
                let value = lower.dropFirst(11).trimmingCharacters(in: .whitespaces)
                if value.contains("close") { keepsAlive = false } else if value.contains("keep-alive") { keepsAlive = true }
            }
        }
        return ParsedRequest(
            method: method, isHead: method == "HEAD", path: resolvedPath, range: range, userAgent: userAgent,
            acceptEncoding: acceptEncoding, keepsAlive: keepsAlive)
    }

    /// Playlists go gzip-compressed when accepted (HLS Authoring Specification); range requests and media unchanged.
    private nonisolated static func encoded(
        _ body: AirPlayDataBody, for request: ParsedRequest
    ) -> (AirPlayDataBody, String?) {
        guard request.range == nil, body.contentType == AirPlayDataBody.playlistContentType,
              AirPlayGzip.isAccepted(byAcceptEncoding: request.acceptEncoding),
              let compressed = AirPlayGzip.compress(body.data)
        else { return (body, nil) }
        return (AirPlayDataBody(data: compressed, contentType: body.contentType), "gzip")
    }

    private nonisolated static func sendStatus(_ status: String, extraHeaders: String = "", on connection: NWConnection) {
        let header = "HTTP/1.1 \(status)\r\n\(extraHeaders)Content-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Sends `body` (or its requested range) after the header; true if sent whole, leaving the connection open when keep-alive.
    private nonisolated static func sendBody(
        _ body: AirPlayDataBody, resource: String, request: ParsedRequest, contentEncoding: String? = nil,
        on connection: NWConnection
    ) async -> Bool {
        let total = body.data.count
        var range = 0..<total
        var status = "200 OK"
        var contentRange = ""
        if let header = request.range {
            guard total > 0, let byteRange = parseByteRange(header, total: total) else {
                // The caller cancels the connection on false, so the status must be sent first.
                let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\n"
                    + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                try? await send(Data(header.utf8), on: connection)
                return false
            }
            range = byteRange.lowerBound..<(byteRange.upperBound + 1)
            status = "206 Partial Content"
            contentRange = "Content-Range: bytes \(byteRange.lowerBound)-\(byteRange.upperBound)/\(total)\r\n"
        }
        logger.info("AirPlay HTTP \(request.method, privacy: .public) \(resource, privacy: .public) [\(request.range ?? "all", privacy: .public)] -> \(status, privacy: .public) (\(range.count) of \(total) B) ua=\(request.userAgent ?? "none", privacy: .public)")
        let connectionHeader = request.keepsAlive ? "keep-alive" : "close"
        let encodingHeader = contentEncoding.map { "Content-Encoding: \($0)\r\nVary: Accept-Encoding\r\n" } ?? ""
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(body.contentType)\r\n\(encodingHeader)\(contentRange)Content-Length: \(range.count)\r\n"
            + "Accept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nCache-Control: no-cache\r\nConnection: \(connectionHeader)\r\n\r\n"
        do {
            try await send(Data(header.utf8), on: connection)
            guard !request.isHead, !range.isEmpty else { return true }
            try Task.checkCancellation()
            let data = body.data
            // A slice shares the body's storage; the whole body is sent as it is.
            let content = range.count == data.count
                ? data : data[(data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound)]
            try await send(content, on: connection)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private nonisolated static func parseByteRange(_ header: String, total: Int) -> ClosedRange<Int>? {
        let trimmed = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6))
        guard !spec.contains(",") else { return nil }
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            let start = max(0, total - suffix)
            return start...(total - 1)
        }
        guard let start = Int(parts[0]), start >= 0, start < total else { return nil }
        if parts[1].isEmpty {
            return start...(total - 1)
        }
        guard let end = Int(parts[1]), end >= start else { return nil }
        return start...min(end, total - 1)
    }

    private nonisolated static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return switch host {
        case .ipv4(let address): address.isLoopback
        case .ipv6(let address): address.isLoopback
        default: false
        }
    }

    // MARK: - LAN Address Resolution

    private nonisolated static func primaryLANIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferred: [(priority: Int, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            guard !ip.hasPrefix("169.254.") else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let priority: Int = switch name {
            case "en0": 0
            case "en1": 1
            default: name.hasPrefix("en") ? 2 : 3
            }
            preferred.append((priority, ip))
        }
        return preferred.min(by: { $0.priority < $1.priority })?.address
    }
}
