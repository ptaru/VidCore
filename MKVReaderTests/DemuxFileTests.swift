import XCTest
@testable import MKV

final class DemuxFileTests: XCTestCase {
    private var url: URL!
    private var bytes: [UInt8] = []

    override func setUpWithError() throws {
        // Forty and a bit windows of a position-dependent pattern.
        let count = MKVDemuxFile.windowSize * 40 + 12_345
        bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("demuxfile-\(UUID().uuidString).bin")
        try Data(bytes).write(to: url)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: url)
    }

    func testReadsMatchTheFileAcrossBlockBoundaries() throws {
        let file = try MKVDemuxFile(url: url)
        XCTAssertEqual(file.size, Int64(bytes.count))
        let block = MKVDemuxFile.windowSize
        let ranges: [(Int, Int)] = [(0, 16), (block - 3, 7), (block * 2 - 100, block + 200), (bytes.count - 9, 9), (5, 0)]
        for (offset, count) in ranges {
            XCTAssertEqual([UInt8](try file.read(at: Int64(offset), count: count)), Array(bytes[offset..<(offset + count)]))
        }
        let middle = bytes.count / 2 + 1
        XCTAssertEqual([UInt8](try file.readUncached(at: Int64(middle), count: 300)), Array(bytes[middle..<(middle + 300)]))
        XCTAssertThrowsError(try file.read(at: Int64(bytes.count - 2), count: 3))
    }

    func testVideoPayloadSurvivesWindowEvictionAndRestoresPrefixes() throws {
        let file = try MKVDemuxFile(url: url)
        let window = MKVDemuxFile.windowSize
        _ = try file.read(at: 0, count: 4)
        let cached = try file.videoPayload(at: 30, count: 500, prefix: Data())
        let prefix = Data([1, 2, 3])
        let split = try file.videoPayload(at: 500, count: window * 2, prefix: prefix)
        file.reposition(to: Int64(window * 4))
        for index in 4...10 { _ = try file.read(at: Int64(index * window), count: 4) }
        XCTAssertEqual(cached, Data(bytes[30..<530]))
        XCTAssertEqual(split, prefix + Data(bytes[500..<(500 + window * 2)]))
        XCTAssertEqual(try file.videoPayload(at: 0, count: 0, prefix: prefix), prefix)
    }

    func testRepositionDropsReadAheadButReadsStayCorrect() throws {
        let file = try MKVDemuxFile(url: url)
        _ = try file.read(at: 0, count: 64)
        file.reposition(to: Int64(MKVDemuxFile.windowSize * 3))
        let offset = MKVDemuxFile.windowSize * 3 + 10
        XCTAssertEqual([UInt8](try file.read(at: Int64(offset), count: 100)), Array(bytes[offset..<(offset + 100)]))
        XCTAssertEqual([UInt8](try file.read(at: 70, count: 30)), Array(bytes[70..<100]))
    }

    func testAbortInterruptsReadsUntilCleared() throws {
        let file = try MKVDemuxFile(url: url)
        file.requestAbort()
        XCTAssertThrowsError(try file.read(at: 0, count: 8)) { guard case MKVDemuxError.interrupted = $0 else { return XCTFail("\($0)") } }
        XCTAssertThrowsError(try file.readUncached(at: 0, count: 8))
        file.clearAbort()
        XCTAssertEqual([UInt8](try file.read(at: 0, count: 8)), Array(bytes[0..<8]))
    }

    func testAnExpiredDeadlineInterruptsAndZeroRemovesIt() throws {
        let file = try MKVDemuxFile(url: url)
        file.setDeadline(seconds: 0.000_001)
        Thread.sleep(forTimeInterval: 0.01)
        XCTAssertThrowsError(try file.read(at: Int64(MKVDemuxFile.windowSize * 2), count: 8))
        file.setDeadline(seconds: 0)
        XCTAssertEqual([UInt8](try file.read(at: 8, count: 8)), Array(bytes[8..<16]))
    }

    func testPayloadsReuseTheHeaderWindowAndWindowsStartAtTheirHeader() throws {
        let file = try MKVDemuxFile(url: url)
        let window = MKVDemuxFile.windowSize
        func readBytes(_ body: () throws -> Void) rethrows -> Int64 {
            let before = MKVDemuxByteCounts.current.read
            try body()
            return MKVDemuxByteCounts.current.read - before
        }
        // A header, then a payload starting inside its window and running past it.
        let header = 1_000
        XCTAssertEqual(try readBytes { _ = try file.read(at: Int64(header), count: 12) }, Int64(window))
        let payload = (offset: header + 12, count: window * 2)
        var data = Data()
        XCTAssertEqual(try readBytes { data = try file.read(at: Int64(payload.offset), count: payload.count) },
                       Int64(payload.offset + payload.count - header - window))
        XCTAssertEqual([UInt8](data), Array(bytes[payload.offset..<(payload.offset + payload.count)]))
        // The next header's window starts at it, not at an aligned boundary before it.
        let next = payload.offset + payload.count
        XCTAssertEqual(try readBytes { _ = try file.read(at: Int64(next), count: 8) }, Int64(window))
        XCTAssertEqual(try readBytes { _ = try file.read(at: Int64(next + window - 8), count: 8) }, 0)
    }

    func testRepositionPrefetchesTheTargetWindow() throws {
        let file = try MKVDemuxFile(url: url)
        let target = MKVDemuxFile.windowSize * 7 + 33
        file.reposition(to: Int64(target))
        let deadline = Date().addingTimeInterval(2)
        var read: Int64 = 0
        let before = MKVDemuxByteCounts.current.read
        while Date() < deadline, MKVDemuxByteCounts.current.read - before < Int64(MKVDemuxFile.windowSize) {
            Thread.sleep(forTimeInterval: 0.005)
        }
        read = MKVDemuxByteCounts.current.read
        XCTAssertEqual([UInt8](try file.read(at: Int64(target + 100), count: 50)), Array(bytes[(target + 100)..<(target + 150)]))
        XCTAssertEqual(MKVDemuxByteCounts.current.read, read, "served from the prefetched window")
    }
}
