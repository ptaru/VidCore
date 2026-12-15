import AVFoundation
import Foundation
import os
import XCTest
@testable import VidCoreEngine

/// The AirPlay HTTP server and HLS stream copy, against in-memory bodies and generated MKVs
/// (see docs/engineering-guide.md#test-fixtures).
final class AirPlayHTTPServerTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "mkv"), "missing fixture \(name).mkv")
    }

    private struct StaticSource: AirPlayStreamSource {
        let data: Data
        let info = AirPlayHLSStreamInfo(
            videoVariants: [AirPlayHLSVideoVariant(
                id: "v0", width: 320, height: 180, frameRate: 25, bandwidth: 1_000_000, averageBandwidth: 1_000_000,
                codec: "hvc1.1.6.L60.B0", supplementalCodecs: nil, videoRange: "SDR", isStreamCopy: true)],
            audioRenditions: [])
        let entryResource = "seg_0.m4s"
        func body(for resource: String, userAgent: String?, baseURL: URL) async throws -> AirPlayDataBody? {
            resource == entryResource ? AirPlayDataBody(data: data, contentType: "video/mp4") : nil
        }
        func diagnostics() async -> AirPlayDiagnostics { AirPlayDiagnostics(stream: info, segments: nil) }
        func stop() async {}
    }


    /// Range edge cases: suffix, past the end, open ends, unsatisfiable/malformed specs, and HEAD.
    func testRangeEdgeCasesAndHead() async throws {
        let data = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let n = data.count
        let stream = StaticSource(data: data)
        let server = AirPlayHTTPServer(source: stream)
        let url = try await server.start(loopbackOnly: true)
        defer { Task { await server.stop() } }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func get(_ range: String?, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url)
            request.httpMethod = method
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            do {
                let (body, response) = try await session.data(for: request)
                return (body, try XCTUnwrap(response as? HTTPURLResponse))
            } catch {
                XCTFail("\(method) \(range ?? "no range"): \(error.localizedDescription)")
                throw error
            }
        }

        let satisfiable: [(String, Range<Int>)] = [
            ("bytes=0-0", 0..<1), ("bytes=\(n - 1)-", (n - 1)..<n), ("bytes=-100", (n - 100)..<n),
            ("bytes=-\(n * 2)", 0..<n), ("bytes=9000-20000", 9000..<n), (" BYTES=10-19 ", 10..<20),
        ]
        for (range, expected) in satisfiable {
            let (body, response) = try await get(range)
            XCTAssertEqual(response.statusCode, 206, range)
            XCTAssertEqual(body, data.subdata(in: expected), range)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"),
                           "bytes \(expected.lowerBound)-\(expected.upperBound - 1)/\(n)", range)
        }
        for range in ["bytes=\(n)-", "bytes=\(n + 5)-\(n + 9)", "bytes=-0", "bytes=5-2", "bytes=0-1,4-5",
                      "bytes=a-b", "items=0-1", "bytes=--1", "bytes=-5-"] {
            let (body, response) = try await get(range)
            XCTAssertEqual(response.statusCode, 416, range)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes */\(n)", range)
            XCTAssertTrue(body.isEmpty, range)
        }

        let (whole, full) = try await get(nil)
        XCTAssertEqual(full.statusCode, 200)
        XCTAssertEqual(whole, data)
        let (headBody, head) = try await get(nil, method: "HEAD")
        XCTAssertEqual(head.statusCode, 200)
        XCTAssertTrue(headBody.isEmpty)
        XCTAssertEqual(head.value(forHTTPHeaderField: "Content-Length"), "\(n)")
        XCTAssertEqual(head.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        let (rangedHeadBody, rangedHead) = try await get("bytes=-100", method: "HEAD")
        XCTAssertEqual(rangedHead.statusCode, 206)
        XCTAssertTrue(rangedHeadBody.isEmpty)
        XCTAssertEqual(rangedHead.value(forHTTPHeaderField: "Content-Length"), "100")
        let (_, post) = try await get(nil, method: "POST")
        XCTAssertGreaterThanOrEqual(post.statusCode, 400, "only GET and HEAD are served")
    }

    /// AVPlayer fetches segment after segment: responses keep the connection open for the next.
    func testServerKeepsConnectionsAlive() async throws {
        let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        let stream = StaticSource(data: data)
        let server = AirPlayHTTPServer(source: stream)
        let url = try await server.start(loopbackOnly: true)
        defer { Task { await server.stop() } }

        final class Metrics: NSObject, URLSessionTaskDelegate, Sendable {
            let reused = OSAllocatedUnfairLock(initialState: [Bool]())
            func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
                reused.withLock { $0.append(metrics.transactionMetrics.last?.isReusedConnection ?? false) }
            }
        }
        let metrics = Metrics()
        let session = URLSession(configuration: .ephemeral, delegate: metrics, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for range in ["bytes=0-", "bytes=1000-1999", "bytes=299000-"] {
            var request = URLRequest(url: url)
            request.setValue(range, forHTTPHeaderField: "Range")
            let (body, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
            let start = Int(range.dropFirst(6).split(separator: "-")[0])!
            XCTAssertEqual(body, data.subdata(in: start..<min(data.count, start + body.count)))
            XCTAssertEqual(body.count, range == "bytes=1000-1999" ? 1000 : data.count - start)
        }
        let reused = metrics.reused.withLock { $0 }
        XCTAssertEqual(reused.count, 3)
        XCTAssertEqual(reused.dropFirst().filter { $0 }.count, 2, "later requests should reuse the first connection")
    }

    /// A client cancels an HTTP/1.1 request by closing its connection (as AVPlayer does on
    /// seek); the server must stop waiting for the body or the held segment blocks the next generation.
    func testServerCancelsBodyWhenClientGoesAway() async throws {
        actor Stalled: AirPlayStreamSource {
            nonisolated let info = StaticSource(data: Data()).info
            nonisolated let entryResource = "stalled"
            var started = 0
            var cancelled = 0
            func body(for resource: String, userAgent: String?, baseURL: URL) async throws -> AirPlayDataBody? {
                started += 1
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled += 1
                    throw error
                }
                return nil
            }
            func diagnostics() async -> AirPlayDiagnostics { AirPlayDiagnostics(stream: info, segments: nil) }
            func stop() async {}
            func counts() -> (started: Int, cancelled: Int) { (started, cancelled) }
        }
        let source = Stalled()
        let server = AirPlayHTTPServer(source: source)
        let url = try await server.start(loopbackOnly: true)
        defer { Task { await server.stop() } }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: url)
        task.resume()
        let deadline = ContinuousClock.now + .seconds(5)
        while await source.counts().started == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await source.counts().started
        XCTAssertEqual(started, 1)
        task.cancel()
        while await source.counts().cancelled == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelled = await source.counts().cancelled
        XCTAssertEqual(cancelled, 1, "the body should be cancelled once the client goes")
    }

    /// Request heads split at their blank line regardless of read boundaries; partial and
    /// oversized heads are not requests.
    func testRequestHeadsKeepTheirBoundaries() async {
        typealias Received = AirPlayHTTPServer.Received
        func heads(_ reads: [String], close: Bool = true) async -> (heads: [String], unread: String) {
            var queue = reads.map { Received(data: Data($0.utf8), closed: false) }
            if close { queue.append(Received(data: nil, closed: true)) }
            var unread = Data()
            var closed = false
            var result: [String] = []
            while let head = await AirPlayHTTPServer.nextRequestHead(unread: &unread, closed: &closed, receive: {
                queue.isEmpty ? Received(data: nil, closed: true) : queue.removeFirst()
            }) {
                result.append(String(decoding: head, as: UTF8.self))
            }
            return (result, String(decoding: unread, as: UTF8.self))
        }
        let a = "GET /a HTTP/1.1\r\nRange: bytes=0-1\r\n\r\n"
        let b = "HEAD /b HTTP/1.1\r\n\r\n"
        let coalesced = await heads([a + b])
        XCTAssertEqual(coalesced.heads, [a, b])
        let split = await heads(["GET /a HTTP/1.1\r\nRange: bytes=0-1\r", "\n\r", "\n" + b])
        XCTAssertEqual(split.heads, [a, b])
        let partial = await heads([a + "GET /c HT"])
        XCTAssertEqual(partial.heads, [a], "a partial head at the end is not a request")
        let oversized = await heads([a, "GET /" + String(repeating: "x", count: 70_000) + " HTTP/1.1\r\n\r\n"])
        XCTAssertEqual(oversized.heads, [a])
    }

    /// Pipelined requests get two responses, in order, each with its own range, on one connection.
    func testPipelinedRequestsAnswerInOrder() async throws {
        let data = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 3) })
        let server = AirPlayHTTPServer(source: StaticSource(data: data))
        let url = try await server.start(loopbackOnly: true)
        defer { Task { await server.stop() } }
        let socket = try RawSocket(host: "127.0.0.1", port: try XCTUnwrap(url.port))
        defer { socket.close() }
        let request = { (method: String, range: String) in
            "\(method) \(url.path) HTTP/1.1\r\nHost: x\r\nRange: bytes=\(range)\r\n\r\n"
        }
        try socket.write(request("GET", "0-9") + request("HEAD", "100-199") + request("GET", "20-29"))
        let first = try socket.readResponse()
        XCTAssertTrue(first.head.hasPrefix("HTTP/1.1 206"), first.head)
        XCTAssertEqual(first.body, data.subdata(in: 0..<10))
        let second = try socket.readResponse(isHead: true)
        XCTAssertTrue(second.head.contains("Content-Range: bytes 100-199/10000"), second.head)
        XCTAssertTrue(second.body.isEmpty)
        let third = try socket.readResponse()
        XCTAssertTrue(third.head.contains("Content-Range: bytes 20-29/10000"), third.head)
        XCTAssertEqual(third.body, data.subdata(in: 20..<30))
    }

    /// A loopback-only listener is unreachable from the network address but serves its loopback URL.
    func testLoopbackOnlyListenerRefusesOtherInterfaces() async throws {
        let server = AirPlayHTTPServer(source: StaticSource(data: Data(repeating: 1, count: 16)))
        let url = try await server.start(loopbackOnly: true)
        defer { Task { await server.stop() } }
        let port = try XCTUnwrap(url.port)
        let (body, _) = try await URLSession(configuration: .ephemeral).data(from: url)
        XCTAssertEqual(body.count, 16)
        guard let lan = RawSocket.lanIPv4Address() else {
            throw XCTSkip("no non-loopback IPv4 interface to test from")
        }
        XCTAssertThrowsError(try RawSocket(host: lan, port: port), "reachable on \(lan)")

        let lanServer = AirPlayHTTPServer(source: StaticSource(data: Data(repeating: 1, count: 16)))
        let lanURL = try await lanServer.start()
        defer { Task { await lanServer.stop() } }
        XCTAssertNoThrow(try RawSocket(host: try XCTUnwrap(lanURL.host), port: try XCTUnwrap(lanURL.port)).close())
    }

    /// The random access probe reads the sampled keyframes themselves: H.264 IDRs pass and
    /// recovery-point I-frames fail, HEVC CRAs pass (open GOP included), unreadable input is inconclusive.
    func testRandomAccessEvidence() throws {
        func evidence(_ url: URL, stream: Int32 = 0) -> FFmpegRandomAccessEvidence {
            FFmpegMuxer.randomAccessEvidence(for: url, streamIndex: stream, samples: 8)
        }
        XCTAssertEqual(evidence(try fixture("h264-idr")), .verified)
        XCTAssertEqual(evidence(try fixture("h264-open-gop")), .rejected)
        XCTAssertEqual(evidence(try fixture("hevc-eac3")), .verified)
        XCTAssertEqual(evidence(try fixture("mpeg2-interlaced")), .notApplicable)
        XCTAssertEqual(evidence(try fixture("h264-idr"), stream: 5), .inconclusive)
        XCTAssertEqual(evidence(URL(fileURLWithPath: "/nonexistent.mkv")), .inconclusive)
        let truncated = FileManager.default.temporaryDirectory.appendingPathComponent("truncated-\(UUID()).mkv")
        defer { try? FileManager.default.removeItem(at: truncated) }
        try Data(try Data(contentsOf: try fixture("h264-idr")).prefix(4_000)).write(to: truncated)
        XCTAssertNotEqual(evidence(truncated), .verified)
    }

    /// A copied I-frame playlist's keyframe stands for its whole window, so each fragment starts
    /// at its window's start (Apple's mediastreamvalidator, 535024); the keyframe's reordering
    /// delay or a one-frame sample duration used to put later fragments early.
    func testCopiedKeyframeFragmentsStartAtTheirWindows() async throws {
        let mkv = try fixture("hevc-eac3")
        let windows = (0..<3).map { AirPlaySegmentWindow(index: $0, start: Double($0), end: Double($0 + 1)) }
        let generator = try AirPlayCopySegmentGenerator(
            content: .keyframes(streamIndex: 0), sourceURL: mkv, rangeOrigin: 0, tagsDolbyVisionAsHEVC: false,
            first: windows[0])
        defer { generator.stop() }
        var starts: [UInt64] = []
        for window in windows {
            let fragment = [UInt8](try await generator.segment(for: window))
            let at = try XCTUnwrap(fragment.indices.dropLast(12).first {
                fragment[$0] == 0x74 && fragment[$0 + 1] == 0x66 && fragment[$0 + 2] == 0x64 && fragment[$0 + 3] == 0x74
            }, "no tfdt in window \(window.index)")
            let width = fragment[at + 4] == 1 ? 8 : 4
            starts.append(fragment[(at + 8)..<(at + 8 + width)].reduce(0) { $0 << 8 | UInt64($1) })
        }
        XCTAssertEqual(starts[0], 0, "\(starts)")
        XCTAssertGreaterThan(starts[1], 0, "\(starts)")
        XCTAssertEqual(starts[2], 2 * starts[1], "\(starts)")
    }

    /// An open GOP's leading pictures precede their keyframe, so EXTINF must run between those
    /// earliest pictures (Apple's validator, 535024); hevc-eac3's keyframes are CRAs with RASL.
    func testCopiedVideoDurationsRunBetweenEarliestPictures() throws {
        let mkv = try fixture("hevc-eac3")
        let earliest = FFmpegMuxer.earliestPresentationTimes(for: mkv, streamIndex: 0, keyframeTimes: [1, 2]).map(\.doubleValue)
        XCTAssertEqual(earliest.count, 2)
        XCTAssertTrue(earliest.allSatisfy { $0 < 1.999 }, "\(earliest)")
        XCTAssertLessThan(earliest[0], 1, "\(earliest)")
        let windows = (0..<3).map { AirPlaySegmentWindow(index: $0, start: Double($0), end: Double($0 + 1)) }
        let durations = AirPlayHLSStream.copiedVideoDurations(windows, url: mkv, streamIndex: 0)
        XCTAssertEqual(durations[0], earliest[0], accuracy: 1e-6)
        XCTAssertEqual(durations[1], earliest[1] - earliest[0], accuracy: 1e-6)
        XCTAssertEqual(durations.reduce(0, +), 3, accuracy: 1e-6)
    }

    /// After a seek, Matroska gives the keyframe (and an open GOP's first leading picture) no
    /// decode time; copied mid-file output must still have increasing decode times. With E-AC-3
    /// the moov is delayed to the first flush, which must still return that segment's media.
    func testStreamCopyFromMidFileProducesItsOwnFragment() throws {
        let mkv = try fixture("hevc-eac3")
        for streams in [[0], [0, 1]] {
            for start in [1.0, 3.0] {
                let label = "streams \(streams) from \(start) s"
                let muxer = try FFmpegMuxer.fragmentedMP4()
                defer { muxer.abort() }
                muxer.preserveCopiedTimestamps = true
                try muxer.addCopiedStreams(
                    from: mkv, streamIndices: streams.map(NSNumber.init), startTime: start, endTime: start + 2,
                    alignToKeyframe: true)
                XCTAssertEqual(muxer.copyOrigin, start, accuracy: 0.01, label)
                muxer.fragmentBaseTimeOffset = muxer.copyOrigin
                try muxer.writeHeader()
                var initSegment = try muxer.drainInitSegment()
                XCTAssertNoThrow(try muxer.copyPackets(through: .infinity), label)
                let fragment = try muxer.flushFragment()
                XCTAssertNotNil(fragment.range(of: Data("moof".utf8)), label)
                XCTAssertNotNil(fragment.range(of: Data("mdat".utf8)), label)
                XCTAssertGreaterThan(fragment.count, 1000, label)
                initSegment += try muxer.drainInitSegment()
                XCTAssertNotNil(initSegment.range(of: Data("moov".utf8)), label)
            }
        }
    }

    /// Files keeping HEVC parameter sets only in the stream must get them in the copied MP4's
    /// hvcC record, or Apple's decoders can't read it.
    func testStreamCopyMovesInBandParameterSetsIntoHeader() async throws {
        let mkv = try fixture("hevc-inband-parameters")
        let muxer = try FFmpegMuxer.fragmentedMP4()
        defer { muxer.abort() }
        muxer.preserveCopiedTimestamps = true
        try muxer.addCopiedStreams(from: mkv, streamIndices: [0, 1], startTime: 2, endTime: 4, alignToKeyframe: true)
        muxer.fragmentBaseTimeOffset = muxer.copyOrigin
        try muxer.writeHeader()
        var movie = try muxer.drainInitSegment()
        try muxer.copyPackets(through: .infinity)
        let fragment = try muxer.flushFragment()
        movie += try muxer.drainInitSegment()
        movie += fragment

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("inband-\(UUID().uuidString).mp4")
        try movie.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        let sets = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        let hvcC = try XCTUnwrap(sets?["hvcC"] as? Data)
        XCTAssertEqual(hvcC.count > 22 ? hvcC[hvcC.startIndex + 22] : 0, 3, "VPS, SPS and PPS arrays")
        let generator = AVAssetImageGenerator(asset: asset)
        _ = try await generator.image(at: .zero)
    }
}

/// A blocking IPv4 TCP client, for requests URLSession won't make.
private final class RawSocket {
    struct Failure: Error { let call: String }
    private let fd: Int32
    private var buffered = Data()

    init(host: String, port: Int) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(call: "socket") }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        inet_pton(AF_INET, host, &address.sin_addr)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else {
            Darwin.close(fd)
            throw Failure(call: "connect")
        }
    }

    func close() { Darwin.close(fd) }

    func write(_ text: String) throws {
        let bytes = Array(text.utf8)
        guard Darwin.write(fd, bytes, bytes.count) == bytes.count else { throw Failure(call: "write") }
    }

    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = read(fd, &chunk, chunk.count)
        guard count > 0 else { throw Failure(call: "read") }
        buffered.append(contentsOf: chunk[0..<count])
    }

    /// The next response's head and its Content-Length body (none for HEAD).
    func readResponse(isHead: Bool = false) throws -> (head: String, body: Data) {
        let terminator = Data("\r\n\r\n".utf8)
        while buffered.range(of: terminator) == nil { try fill() }
        let end = buffered.range(of: terminator)!.upperBound
        let head = String(decoding: buffered[buffered.startIndex..<end], as: UTF8.self)
        buffered = Data(buffered[end...])
        let length = head.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        let bodyLength = isHead ? 0 : length
        while buffered.count < bodyLength { try fill() }
        let body = Data(buffered.prefix(bodyLength))
        buffered = Data(buffered.dropFirst(bodyLength))
        return (head, body)
    }

    static func lanIPv4Address() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254.") { return ip }
        }
        return nil
    }
}
