import Network
import XCTest
@testable import VidCoreEngine

/// Reads a file over HTTP from a server that drops the connection partway.
final class HTTPSourceTests: XCTestCase {
    func testReadingResumesAfterTheServerIsBrieflyUnavailable() async throws {
        let origin = try await Origin(cutAt: 6_000_000, refusals: 3)
        let demuxer = try FFmpegDemuxer(url: origin.url)
        XCTAssertEqual(readToEnd(demuxer), .endOfFile)
        XCTAssertEqual(origin.refusalsLeft, 0)
    }

    func testAnInterruptedReadIsNotReportedAgainAtTheEnd() async throws {
        let origin = try await Origin(cutAt: 6_000_000, stalls: true)
        let demuxer = try FFmpegDemuxer(url: origin.url)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { demuxer.requestAbortIO() }
        XCTAssertEqual(readToEnd(demuxer), .interrupted)
        origin.recover()
        demuxer.clearAbortIO()
        XCTAssertEqual(demuxer.seek(to: 0), 0)
        XCTAssertEqual(readToEnd(demuxer), .endOfFile)
    }

    private func readToEnd(_ demuxer: FFmpegDemuxer) -> FFmpegDemuxReadStatus {
        while true {
            var status = FFmpegDemuxReadStatus.endOfFile
            var code: Int32 = 0
            let packet = demuxer.readPacket(status: &status, code: &code, videoOnly: false, skipAudio: false,
                                            audioEndFloor: .nan)
            if packet == nil, status != .retry, status != .skipped { return status }
        }
    }
}

/// Serves a sound file with ranges. The first response that crosses `cutAt` ends there and the next `refusals` requests
/// are refused; with `stalls`, responses that start before it stop there but stay open until `recover()`.
/// @unchecked Sendable: `queue` owns the listener's callbacks, and `lock` guards the mutable state.
private final class Origin: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "HTTPSourceTests.origin")
    private let lock = NSLock()
    private let data: Data
    private let cut: Int
    private var refusals: Int
    private var dropped = false
    private var stalls: Bool
    private var stalled: [NWConnection] = []

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/film.wav")! }
    var refusalsLeft: Int { lock.withLock { refusals } }
    func recover() {
        lock.withLock {
            stalls = false
            stalled.forEach { $0.cancel() }
            stalled = []
        }
    }

    init(cutAt cut: Int, refusals: Int = 0, stalls: Bool = false) async throws {
        // Silent PCM opens from its header alone, so the cut is met while reading packets.
        func little<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let samples = 8_000_000
        var file = Data("RIFF".utf8) + little(UInt32(samples + 36)) + Data("WAVEfmt ".utf8)
        file += little(UInt32(16)) + little(UInt16(1)) + little(UInt16(2)) + little(UInt32(48_000))
        file += little(UInt32(192_000)) + little(UInt16(4)) + little(UInt16(16))
        file += Data("data".utf8) + little(UInt32(samples)) + Data(count: samples)
        data = file
        self.cut = cut
        self.refusals = refusals
        self.stalls = stalls
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { request, _, _, _ in
                self.answer(connection, request: request ?? Data())
            }
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }

    private func answer(_ connection: NWConnection, request: Data) {
        let text = String(decoding: request, as: UTF8.self)
        let range = text.lowercased().split(separator: "bytes=").dropFirst().first?
            .prefix { $0.isNumber || $0 == "-" }.split(separator: "-").compactMap { Int($0) } ?? []
        let first = range.first ?? 0
        let last = range.count > 1 ? range[1] : data.count - 1
        var holds = false
        let end: Int? = lock.withLock {
            if stalls {
                guard first < cut else { return last + 1 }
                holds = true
                stalled.append(connection)
                return cut
            }
            if dropped, refusals > 0 {
                refusals -= 1
                return nil
            }
            guard !dropped, first < cut else { return last + 1 }
            dropped = true
            return cut
        }
        var response: Data
        if let end {
            response = Data("""
            HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(first)-\(last)/\(data.count)\r\n\
            Content-Length: \(last - first + 1)\r\nETag: "film"\r\nConnection: close\r\n\r\n
            """.utf8)
            response += data[first..<end]
        } else {
            response = Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        let stays = holds
        connection.send(content: response, isComplete: !stays, completion: .contentProcessed { _ in
            if !stays { connection.cancel() }
        })
    }
}
