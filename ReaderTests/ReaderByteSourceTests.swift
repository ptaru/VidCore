import XCTest
@testable import MKV

extension ReaderTests {
    func testAsyncRangeCancellationPreservesIndependentBufferedConsumer() async throws {
        let base = ControlledMetadataSource(data: Data(repeating: 7, count: 16), heldOffsets: [0])
        let source = MKVBufferedByteSource(base: base, blockSize: 8, maximumBytes: 16)
        let token = IndexingCancellationToken()
        let first = Task {
            let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: 16, bufferSize: 8,
                context: .init(intent: .canonicalRangeProbe(0..<16, trackIndex: 0), cancellationToken: token))
            return try await reader.readByte()
        }
        await base.waitForRead(at: 0)
        let second = Task {
            let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: 16, bufferSize: 8)
            return try await reader.readByte()
        }
        token.cancel()
        await assertThrowsAsync { _ = try await first.value }
        XCTAssertTrue(base.completeFirst(at: 0))
        let survivingByte = try await second.value
        XCTAssertEqual(survivingByte, 7)
        XCTAssertEqual(base.requests().count, 1)
        let cached = try await source.readData(length: 8, from: 0)
        XCTAssertEqual(cached, Data(repeating: 7, count: 8))
    }

    func testAsyncByteReadTimeoutAndTaskCancellationIgnoreLateCallbacks() async throws {
        let timedSource = ControlledMetadataSource(data: Data([7]), heldOffsets: [0])
        await assertThrowsAsync {
            _ = try await timedSource.readData(length: 1, from: 0, context: IndexingContext(intent: .header, timeoutSeconds: 0.01))
        }
        XCTAssertTrue(timedSource.completeFirst(at: 0))
        let cancelledSource = ControlledMetadataSource(data: Data([9]), heldOffsets: [0])
        let task = Task { try await cancelledSource.readData(length: 1, from: 0) }
        await cancelledSource.waitForRead(at: 0)
        task.cancel()
        await assertThrowsAsync { _ = try await task.value }
        XCTAssertTrue(cancelledSource.completeFirst(at: 0))
        let token = IndexingCancellationToken(); token.cancel()
        await assertThrowsAsync {
            _ = try await cancelledSource.readData(length: 1, from: 0,
                context: IndexingContext(intent: .header, cancellationToken: token))
        }
        XCTAssertEqual(cancelledSource.requests().count, 1)
    }

    func testRangeReaderVINTFastAndCrossingPathsMatch() async throws {
        for length in 1...8 {
            let encoded = [UInt8(0x80 >> (length - 1))] + Array(repeating: UInt8(0x29), count: length - 1)
            let data = Data(encoded + Array(repeating: 0xFF, count: 8))
            var reference = EBMLDataReader(data: data)
            let expected = try reference.readVINT()
            for bufferSize in [1, 3, 8, 64] {
                let source = SparseByteSource(length: Int64(data.count), segments: [(0, data)])
                let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: data.count, bufferSize: bufferSize)
                let result = try await reader.readVINT()
                XCTAssertEqual(result.value, expected.value); XCTAssertEqual(result.rawID, expected.rawID)
                XCTAssertEqual(result.length, expected.length); XCTAssertEqual(reader.absoluteOffset, Int64(length))
                try reader.seek(to: Int64(data.count))
                await assertThrowsAsync { _ = try await reader.readVINT() }
            }
        }
        for bytes in [[UInt8](repeating: 0, count: 8), [0x01, 0x02]] {
            let source = SparseByteSource(length: Int64(bytes.count), segments: [(0, Data(bytes))])
            let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: bytes.count, bufferSize: 64)
            await assertThrowsAsync { _ = try await reader.readVINT() }
        }
    }

    func testChunkedReaderParsesDenseMetadataWithBoundedReads() throws {
        let elements = 100_000
        var data = Data(); data.reserveCapacity(elements * 6)
        for _ in 0..<elements { data.append(contentsOf: [0x81, 0x84, 0x10, 0x20, 0x30, 0x40]) }
        let source = SparseByteSource(length: Int64(data.count), segments: [(0, data)])
        var reader = EBMLReader(byteSource: source)
        let started = DispatchTime.now().uptimeNanoseconds
        var identifiers: Int64 = 0, sizes: Int64 = 0, values: UInt64 = 0
        for _ in 0..<elements {
            identifiers += try reader.readVINT().rawID
            sizes += try reader.readVINT().value
            values += try reader.readUInt(size: 4)
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        XCTAssertEqual(identifiers, Int64(elements) * 0x81)
        XCTAssertEqual(sizes, Int64(elements) * 4)
        XCTAssertEqual(values, UInt64(elements) * 0x10203040)
        XCTAssertEqual(reader.offset, Int64(data.count))
        XCTAssertEqual(source.bytesRead, data.count)
        print("Dense EBML metadata elements=\(elements) elapsedMs=\(elapsedMs) requestedBytes=\(source.bytesRead)")
    }

    func testChunkedReaderCrossesIntegerDataAndVINTBoundariesAndSeeks() throws {
        let chunk = 4096
        var data = Data((0..<(3 * chunk + 13)).map { UInt8($0 % 251) })
        let vint: [UInt8] = [0x01, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD]
        data.replaceSubrange((chunk - 3)..<(chunk + 5), with: vint)
        let source = ControlledMetadataSource(data: data)
        var reader = EBMLReader(byteSource: source)
        for size in 1...8 {
            for start in [0, chunk - 8, chunk - 1, chunk, 2 * chunk - 3] {
                reader.seek(to: Int64(start))
                var expected: UInt64 = 0
                for byte in data[start..<(start + size)] { expected = (expected << 8) | UInt64(byte) }
                XCTAssertEqual(try reader.readUInt(size: size), expected)
                XCTAssertEqual(reader.offset, Int64(start + size))
            }
        }
        reader.seek(to: Int64(chunk - 3))
        let value = try reader.readVINT()
        XCTAssertEqual(value.length, 8); XCTAssertEqual(value.value, 0x0123456789ABCD)
        XCTAssertEqual(value.rawID, 0x010123456789ABCD)
        reader.seek(to: Int64(chunk - 2))
        XCTAssertEqual(try reader.read(size: 9), data.subdata(in: (chunk - 2)..<(chunk + 7)))
        reader.seek(to: 10)
        XCTAssertEqual(try reader.read(size: 5000), data.subdata(in: 10..<5010))
        reader.seek(to: 0)
        XCTAssertEqual(try reader.readVINTByte(), data[0])
        let before = reader.chunkPreparationCount
        for index in 1..<chunk { XCTAssertEqual(try reader.readVINTByte(), data[index]) }
        XCTAssertEqual(reader.chunkPreparationCount, before)
        XCTAssertLessThanOrEqual(reader.chunkCacheState.cached.count, 5)
        // Last-chunk prefetch requests only the bytes actually remaining.
        XCTAssertTrue(source.requests().contains { $0.offset + Int64($0.length) == Int64(data.count) })
        reader.seek(to: Int64(data.count - 1))
        XCTAssertThrowsError(try reader.readUInt(size: 2))
        XCTAssertEqual(reader.offset, Int64(data.count))
        XCTAssertThrowsError(try reader.readVINTByte())
        XCTAssertThrowsError(try reader.read(size: 1))
        XCTAssertEqual(try reader.read(size: 0), Data())
        XCTAssertEqual(try reader.readUInt(size: 0), 0)
        XCTAssertThrowsError(try reader.readUInt(size: -1))
        XCTAssertThrowsError(try reader.read(size: -1))
        reader.seek(to: -1); XCTAssertEqual(reader.offset, 0)
        reader.seek(to: Int64.max); XCTAssertEqual(reader.offset, Int64(data.count))
        XCTAssertTrue(reader.chunkCacheState.cached.isEmpty)
        XCTAssertTrue(reader.chunkCacheState.pending.isEmpty)
    }

    func testChunkedReaderRejectsShortReadsAndErrorsWithoutPoisoningRetries() throws {
        let data = Data((0..<8197).map { UInt8($0 % 251) })
        for fault in [ControlledMetadataSource.Fault.shortRead, .readError] {
            let source = ControlledMetadataSource(data: Data(data.prefix(64)), faults: [0: fault])
            let reader = EBMLReader(byteSource: source)
            XCTAssertThrowsError(try reader.readUInt(size: 1))
            XCTAssertEqual(reader.offset, 0)
            XCTAssertTrue(reader.chunkCacheState.pending.isEmpty)
            XCTAssertEqual(try reader.readUInt(size: 2), 1)
            XCTAssertEqual(source.requests().filter { $0.offset == 0 }.count, 2)
        }
        // Failed asynchronous prefetch is discarded; demand fetch retries it.
        let source = ControlledMetadataSource(data: data, faults: [4096: .shortRead])
        let reader = EBMLReader(byteSource: source)
        XCTAssertEqual(try reader.readUInt(size: 1), 0)
        reader.seek(to: 4096)
        XCTAssertEqual(try reader.readUInt(size: 1), UInt64(data[4096]))
        XCTAssertEqual(source.requests().filter { $0.offset == 4096 }.count, 2)
        XCTAssertFalse(reader.chunkCacheState.pending.contains(4096))
    }

    func testChunkedReaderDropsLatePrefetchWithoutRemovingNewSameOffsetRequests() throws {
        let chunk: Int64 = 4096
        let data = Data((0..<(16 * Int(chunk))).map { UInt8($0 % 251) })
        let source = ControlledMetadataSource(data: data, heldOffsets: [chunk, 2 * chunk, 3 * chunk])
        let reader = EBMLReader(byteSource: source)
        XCTAssertEqual(try reader.readUInt(size: 1), 0)
        XCTAssertEqual(reader.chunkCacheState.pending, [chunk, 2 * chunk, 3 * chunk])
        XCTAssertEqual(source.requests().filter { $0.offset == chunk }.first?.length, 3 * Int(chunk))
        reader.seek(to: 10 * chunk)
        XCTAssertEqual(try reader.readUInt(size: 1), UInt64(data[10 * Int(chunk)]))
        XCTAssertFalse(reader.chunkCacheState.cached.contains(chunk))
        reader.seek(to: 0)
        XCTAssertEqual(try reader.readUInt(size: 1), 0)
        // Complete the obsolete batch after newer reservations exist at the same offsets; nothing may change.
        XCTAssertTrue(source.completeFirst(at: chunk))
        XCTAssertEqual(reader.chunkCacheState.pending, [chunk, 2 * chunk, 3 * chunk])
        XCTAssertTrue(reader.chunkCacheState.pending.contains(2 * chunk))
        XCTAssertFalse(reader.chunkCacheState.cached.contains(2 * chunk))
        XCTAssertTrue(source.completeFirst(at: chunk))
        XCTAssertEqual(reader.chunkCacheState.cached, [0, chunk, 2 * chunk, 3 * chunk])
        reader.seek(to: 2 * chunk)
        XCTAssertEqual(try reader.readUInt(size: 1), UInt64(data[2 * Int(chunk)]))
        XCTAssertLessThanOrEqual(reader.chunkCacheState.cached.count, 5)
        XCTAssertTrue(reader.chunkCacheState.cached.allSatisfy { $0 >= chunk && $0 < 6 * chunk })
        reader.seek(to: reader.fileSize)
        XCTAssertTrue(reader.chunkCacheState.cached.isEmpty)
        XCTAssertTrue(reader.chunkCacheState.pending.isEmpty)
    }

    func testChunkedReaderSparseSeeksRetainBoundedReadAhead() throws {
        let source = SparseByteSource(length: 1_000_000_000, segments: [
            (0, Data([1])), (100_000_000, Data([2])), (900_000_000, Data([3]))
        ])
        let reader = EBMLReader(byteSource: source)
        reader.seek(to: 400_000_000); reader.seek(to: 600_000_000)
        XCTAssertEqual(source.bytesRead, 0) // Unconsumed sparse seeks schedule no I/O.
        for (offset, byte): (Int64, UInt64) in [(0, 1), (100_000_000, 2), (900_000_000, 3)] {
            reader.seek(to: offset)
            XCTAssertEqual(try reader.readUInt(size: 1), byte)
            XCTAssertLessThanOrEqual(reader.chunkCacheState.cached.count, 5)
            XCTAssertLessThanOrEqual(reader.chunkCacheState.pending.count, 3)
        }
        XCTAssertLessThanOrEqual(source.bytesRead, 3 * 64 * 1024, "sparse seeks read only near each target")
    }

    func testBufferedSourceCoalescesOverlapsAndAssemblesExactSubranges() async {
        let bytes = Data(0..<64)
        let base = ControlledMetadataSource(data: bytes, heldOffsets: [0])
        let source = MKVBufferedByteSource(base: base, blockSize: 16, maximumBytes: 64)
        let first = expectation(description: "Cross-block read")
        let second = expectation(description: "Overlapping consumer")
        source.read(length: 35, from: 3) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, bytes.subdata(in: 3..<38)); first.fulfill()
        }
        source.read(length: 8, from: 24) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, bytes.subdata(in: 24..<32)); second.fulfill()
        }
        XCTAssertEqual(base.requests().count, 1)
        XCTAssertTrue(base.completeFirst(at: 0))
        await fulfillment(of: [first, second], timeout: 2)
        XCTAssertEqual(source.storageState.pending, 0)
        let cached = expectation(description: "Reentrant cache hit")
        source.read(length: 8, from: 24) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, bytes.subdata(in: 24..<32))
            source.read(length: 1, from: 0) { data, error in
                XCTAssertNil(error); XCTAssertEqual(data, Data([0])); cached.fulfill()
            }
        }
        await fulfillment(of: [cached], timeout: 2)
        XCTAssertEqual(base.requests().count, 1)
    }

    func testBufferedSourceAssemblesOutOfOrderBlocksAfterCacheEviction() async {
        let bytes = Data(0..<64)
        let base = ControlledMetadataSource(data: bytes, heldOffsets: [0, 16])
        let source = MKVBufferedByteSource(base: base, blockSize: 16, maximumBytes: 16)
        let first = expectation(description: "First physical block")
        let second = expectation(description: "Second physical block")
        let spanning = expectation(description: "Assembly survives cache eviction")
        source.read(length: 16, from: 0) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, bytes.subdata(in: 0..<16)); first.fulfill()
        }
        source.read(length: 16, from: 16) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, bytes.subdata(in: 16..<32)); second.fulfill()
        }
        source.read(length: 16, from: 8) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, bytes.subdata(in: 8..<24)); spanning.fulfill()
        }
        XCTAssertEqual(base.requests().count, 2)
        XCTAssertTrue(base.completeFirst(at: 16))
        XCTAssertEqual(source.storageState.bytes, 16)
        XCTAssertTrue(base.completeFirst(at: 0)) // Evicts block 16 before the spanning read finishes.
        await fulfillment(of: [first, second, spanning], timeout: 2)
        XCTAssertEqual(source.storageState.bytes, 16)
        XCTAssertEqual(source.storageState.pending, 0)
    }

    func testBufferedSourceRetriesFailedBatchesAndBoundsRetentionAtEOF() async throws {
        let bytes = Data(0..<65)
        for fault in [ControlledMetadataSource.Fault.shortRead, .readError] {
            let base = ControlledMetadataSource(data: bytes, faults: [0: fault])
            let source = MKVBufferedByteSource(base: base, blockSize: 16, maximumBytes: 32)
            func read(_ offset: Int64, _ length: Int) async throws -> Data {
                try await withCheckedThrowingContinuation { continuation in
                    source.read(length: length, from: offset) { data, error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume(returning: data ?? Data()) }
                    }
                }
            }
            do { _ = try await read(3, 35); XCTFail("Failed batch must not publish partial blocks") } catch {}
            XCTAssertEqual(source.storageState.bytes, 0)
            XCTAssertEqual(source.storageState.pending, 0)
            let result = try await read(3, 35)
            XCTAssertEqual(result, bytes.subdata(in: 3..<38))
            XCTAssertLessThanOrEqual(source.storageState.bytes, 32)
            let tail = try await read(63, 8)
            XCTAssertEqual(tail, Data([63, 64]))
            XCTAssertLessThanOrEqual(source.storageState.bytes, 32)
            XCTAssertTrue(base.requests().allSatisfy { $0.offset + Int64($0.length) <= 65 })
            let before = base.requests().count
            _ = try await read(0, 1) // The old first block was evicted.
            XCTAssertEqual(base.requests().count, before + 1)
        }
    }

    func testBufferedSourceSharesSequentialPolicyAcrossNewRangeReaders() async throws {
        let bytes = Data(repeating: 7, count: 200_000)
        let base = ControlledMetadataSource(data: bytes)
        let source = MKVBufferedByteSource(base: base, blockSize: 4096,
            maximumBytes: 200_000, preferredSequentialReadSize: 64 * 1024)
        for _ in 0..<2 {
            let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: 200_000, bufferSize: 16 * 1024)
            let readValue1 = try await reader.readByte()
            XCTAssertEqual(readValue1, 7)
            try reader.seek(to: 100_000)
            let readValue2 = try await reader.readByte()
            XCTAssertEqual(readValue2, 7)
        }
        XCTAssertEqual(base.requests().count, 2) // Both readers reuse identical physical blocks.
    }

    func testBufferedSourceKeepsSimultaneousConsumersIndependent() async {
        let base = ControlledMetadataSource(data: Data(repeating: 9, count: 64), heldOffsets: [0])
        let source = MKVBufferedByteSource(base: base, blockSize: 8, maximumBytes: 64)
        let first = expectation(description: "First independent read")
        let second = expectation(description: "Second independent read")
        source.read(length: 8, from: 0) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, Data(repeating: 9, count: 8)); first.fulfill()
        }
        source.read(length: 8, from: 0) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, Data(repeating: 9, count: 8)); second.fulfill()
        }
        XCTAssertEqual(base.requests().count, 1)
        XCTAssertTrue(base.completeFirst(at: 0))
        await fulfillment(of: [first, second], timeout: 2)
    }

    func testBufferedSourceRetriesFailuresAndAllowsReentrantHits() async throws {
        let base = ControlledMetadataSource(data: Data(repeating: 7, count: 64), faults: [0: .shortRead, 8: .readError])
        let source = MKVBufferedByteSource(base: base, blockSize: 8, maximumBytes: 64)
        for offset: Int64 in [0, 8] {
            for _ in 0..<2 {
                await withCheckedContinuation { continuation in
                    source.read(length: 8, from: offset) { _, _ in continuation.resume() }
                }
            }
        }
        XCTAssertEqual(base.requests().count, 4)
        let completed = expectation(description: "Reentrant cached reads finish outside the lock")
        source.read(length: 8, from: 0) { data, error in
            XCTAssertNil(error); XCTAssertEqual(data, Data(repeating: 7, count: 8))
            source.read(length: 8, from: 8) { data, error in
                XCTAssertNil(error); XCTAssertEqual(data, Data(repeating: 7, count: 8))
                completed.fulfill()
            }
        }
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(base.requests().count, 4)
    }

    func testStreamingSkipsDoNotReadSkippedPayload() async throws {
        let source = SparseByteSource(length: 200_000, segments: [
            (0, Data([1])), (100_000, Data([2])), (150_000, Data([3]))
        ])
        let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: 200_000, bufferSize: 16 * 1024)
        let readValue1 = try await reader.readByte()
        XCTAssertEqual(readValue1, 1)
        try reader.seek(to: 100_000)
        let readValue2 = try await reader.readByte()
        XCTAssertEqual(readValue2, 2)
        try reader.seek(to: 150_000)
        let readValue3 = try await reader.readByte()
        XCTAssertEqual(readValue3, 3)
        XCTAssertLessThanOrEqual(source.bytesRead, 3 * 16 * 1024, "skipped payload is not read")
    }

    func testStreamingSlowScanCapsBatchingAndClipsToRangeEnd() async throws {
        let length = 5 * 1024 * 1024 + 7
        let source = SparseByteSource(length: Int64(length), segments: [])
        var clock: UInt64 = 0
        let reader = EBMLStreamingRangeReader(byteSource: source, start: 0,
            length: length, bufferSize: 16 * 1024, readClock: {
                clock += 10_000_000
                return clock
            })
        let readValue1 = try await reader.readData(size: length)
        XCTAssertEqual(readValue1, Data(count: length))
        XCTAssertEqual(reader.requestedBytes, length)
        XCTAssertLessThan(reader.readCount, 16)
        await assertThrowsAsync { _ = try await reader.readByte() }
    }

    func testStreamingBatchReadsAcrossBufferBoundariesAndEOF() async throws {
        let data = Data(0..<16)
        let source = SparseByteSource(length: 16, segments: [(0, data)])
        let reader = EBMLStreamingRangeReader(byteSource: source, start: 0, length: 16, bufferSize: 3)
        let readValue1 = try await reader.readUInt(size: 5)
        XCTAssertEqual(readValue1, 0x0001020304)
        let readValue2 = try await reader.readData(size: 7)
        XCTAssertEqual(readValue2, Data(5..<12))
        let readValue3 = try await reader.readInt(size: 1)
        XCTAssertEqual(readValue3, 12)
        let readValue4 = try await reader.readData(size: 3)
        XCTAssertEqual(readValue4, Data(13..<16))
        XCTAssertEqual(reader.absoluteOffset, 16)
        XCTAssertEqual(reader.requestedBytes, 16)
        await assertThrowsAsync { _ = try await reader.readUInt(size: 1) }
        await assertThrowsAsync { _ = try await reader.readData(size: -1) }
        let failed = EBMLStreamingRangeReader(byteSource: source, start: 14, length: 4, bufferSize: 3)
        await assertThrowsAsync { _ = try await failed.readData(size: 3) } // Reject short source reads.
    }

    func testBlockingWorkersReserveDemandAndCancelQueuedAndRunningReads() async throws {
        let pool = EBMLBlockingWorkerPool(maximumWorkers: 2)
        let source = ControlledMetadataSource(data: Data([7]), heldOffsets: [0], mode: .profiling)
        let bulk = Task {
            try await pool.run(context: .init(intent: .canonicalRangeProbe(0..<1, trackIndex: 0), workPriority: IndexingWorkPriority(priority: 1)), diagnosticsMode: .profiling) {
                try EBMLReader(byteSource: source).readUInt(size: 1)
            }
        }
        await source.waitForRead(at: 0)
        let queued = Task { try await pool.run(context: .init(intent: .canonicalRangeProbe(0..<1, trackIndex: 0), workPriority: IndexingWorkPriority(priority: 1)), diagnosticsMode: .minimal) { 99 } }
        for _ in 0..<10_000 { if await pool.state().queued == 1 { break }; await Task.yield() }
        let occupied = await pool.state()
        XCTAssertEqual(occupied.active, 1); XCTAssertEqual(occupied.queued, 1)
        let demand = try await pool.run(context: .init(intent: .header), diagnosticsMode: .profiling) {
            XCTAssertEqual(EBMLBlockingWorkerPool.context?.intent, .header)
            XCTAssertEqual(MKVIndexingLog.mode, .profiling)
            return try EBMLReader(byteSource: ControlledMetadataSource(data: Data([42]))).readUInt(size: 1)
        }
        XCTAssertEqual(demand, 42) // Progress while the bulk read remains suspended.
        queued.cancel()
        do { _ = try await queued.value; XCTFail("queued cancellation must complete") } catch { }
        bulk.cancel()
        do { _ = try await bulk.value; XCTFail("a cancelled callback wait must release its worker") } catch { }
        XCTAssertTrue(source.completeFirst(at: 0)) // Late callback after cancellation is harmless.
        let empty = await pool.state()
        XCTAssertEqual(empty.active, 0); XCTAssertEqual(empty.queued, 0)
    }

    func testSpeculativeCanonicalWorkPromotesIntoReservedBlockingWorker() async throws {
        let pool = EBMLBlockingWorkerPool(maximumWorkers: 2)
        let source = ControlledMetadataSource(data: Data([7]), heldOffsets: [0])
        let first = Task {
            try await pool.run(context: .init(intent: .canonicalRangeProbe(0..<1, trackIndex: 0), workPriority: IndexingWorkPriority(priority: 1)), diagnosticsMode: .minimal) {
                try EBMLReader(byteSource: source).readUInt(size: 1)
            }
        }
        await source.waitForRead(at: 0)
        let priority = IndexingWorkPriority(priority: 2)
        let speculative = Task {
            try await pool.run(context: .init(intent: .canonicalRangeProbe(0..<1, trackIndex: 0), workPriority: priority), diagnosticsMode: .minimal) { 42 }
        }
        for _ in 0..<10_000 { if await pool.state().queued == 1 { break }; await Task.yield() }
        let waiting = await pool.state()
        XCTAssertEqual(waiting.active, 1); XCTAssertEqual(waiting.queued, 1)
        priority.promote(to: 0)
        let result = try await speculative.value
        XCTAssertEqual(result, 42)
        first.cancel()
        do { _ = try await first.value; XCTFail("cancelled bulk work must finish") } catch { }
        XCTAssertTrue(source.completeFirst(at: 0))
    }

    func testBlockingWorkersHonorCapturedTimeoutAndCancellationToken() async throws {
        let pool = EBMLBlockingWorkerPool(maximumWorkers: 2)
        let source = ControlledMetadataSource(data: Data([7]), heldOffsets: [0])
        do {
            _ = try await pool.run(context: IndexingContext(intent: .header, timeoutSeconds: 0.01), diagnosticsMode: .minimal) {
                try EBMLReader(byteSource: source).readUInt(size: 1)
            }
            XCTFail("a delayed read must time out")
        } catch MKVProviderError.invalidData(let reason) { XCTAssertTrue(reason.contains("timeout")) }
        XCTAssertTrue(source.completeFirst(at: 0))
        let token = IndexingCancellationToken()
        let cancelledSource = ControlledMetadataSource(data: Data([9]), heldOffsets: [0])
        let work = Task {
            try await pool.run(context: IndexingContext(intent: .header, cancellationToken: token), diagnosticsMode: .minimal) {
                try EBMLReader(byteSource: cancelledSource).readUInt(size: 1)
            }
        }
        await cancelledSource.waitForRead(at: 0)
        token.cancel()
        do { _ = try await work.value; XCTFail("captured cancellation must interrupt a read") }
        catch MKVProviderError.cancelled { }
        XCTAssertTrue(cancelledSource.completeFirst(at: 0))
        let state = await pool.state()
        XCTAssertEqual(state.active, 0)
    }

    func testSimultaneousStructuralLoadsKeepWorkerContextAndCancellationIndependent() async throws {
        let url = try XCTUnwrap(Bundle(for: ReaderTests.self).url(forResource: "avc-closed", withExtension: "mkv"))
        let data = try Data(contentsOf: url)
        let first = ControlledMetadataSource(data: data, heldOffsets: [0], mode: .profiling)
        let second = ControlledMetadataSource(data: data, heldOffsets: [0], mode: .profiling)
        let a = Task { try await MKVUnifiedIndexer().load(byteSource: first, context: .init(intent: .header)) }
        let b = Task { try await MKVUnifiedIndexer().load(byteSource: second, context: .init(intent: .header)) }
        await first.waitForRead(at: 0); await second.waitForRead(at: 0)
        XCTAssertEqual(first.firstWorkerContext()?.intent, .header)
        XCTAssertEqual(second.firstWorkerContext()?.intent, .header)
        a.cancel()
        do { _ = try await a.value; XCTFail("cancelled structural discovery must fail") } catch { }
        XCTAssertTrue(first.completeFirst(at: 0))
        XCTAssertTrue(second.completeFirst(at: 0))
        let healthy = try await b.value
        XCTAssertFalse(healthy.tracks.isEmpty)
    }
}
