import Accelerate
@preconcurrency import AVFoundation
import Foundation
import MediaCore
import os

struct StemChannelPlan: Hashable, Sendable {
    /// Each group goes through the model on its own: a stereo pair, or one channel (doubled for a stereo model).
    let groups: [[Int]]
    /// Channels no group covers (surrounds, LFE); they play at the residual's level.
    let residual: [Int]

    /// Front L/R paired, centre alone, rest residual; a mono model takes every channel alone.
    init(format: AVAudioFormat, modelChannels: Int) {
        let count = Int(format.channelCount)
        var groups: [[Int]]
        if count == 1 {
            groups = [[0]]
        } else if let layout = format.channelLayout?.layout.pointee,
            layout.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap
        {
            let bitmap = layout.mChannelBitmap.rawValue
            func index(_ bit: AudioChannelBitmap) -> Int? {
                bitmap & bit.rawValue != 0 ? (bitmap & (bit.rawValue - 1)).nonzeroBitCount : nil
            }
            groups = []
            if let left = index(.bit_Left), let right = index(.bit_Right) { groups.append([left, right]) }
            if let centre = index(.bit_Center) { groups.append([centre]) }
            if groups.isEmpty { groups = [[0, 1]] }
        } else {
            groups = [[0, 1]]
        }
        if modelChannels == 1 { groups = groups.flatMap { $0.map { [$0] } } }
        let covered = Set(groups.flatMap { $0 })
        self.groups = groups
        residual = (0..<count).filter { !covered.contains($0) }
    }
}

/// Chunks around the playhead at source rate; Sendable: state under unfair lock (only bookkeeping/copying under it).
public final class StemStore: Sendable {
    struct Chunk: Sendable {
        /// Absolute index (at `sampleRate`) of the chunk's first sample.
        let firstSample: Int
        let count: Int
        /// Stem → source channel → 16-bit float samples (only grouped channels), halving memory.
        let stems: [String: [Int: [Float16]]]

        init(firstSample: Int, count: Int, stems: [String: [Int: [Float]]]) {
            self.firstSample = firstSample
            self.count = count
            self.stems = stems.mapValues { $0.mapValues(StemStore.packed) }
        }
    }

    private static func packed(_ samples: [Float]) -> [Float16] {
        [Float16](unsafeUninitializedCapacity: samples.count) { output, initialized in
            vDSP.convertElements(of: samples, to: &output)
            initialized = samples.count
        }
    }

    private static func unpacked(_ samples: ArraySlice<Float16>) -> [Float] {
        [Float](unsafeUninitializedCapacity: samples.count) { output, initialized in
            vDSP.convertElements(of: samples, to: &output)
            initialized = samples.count
        }
    }

    private struct State {
        var sampleRate = 0.0
        var plan: StemChannelPlan?
        var chunks: [Int: Chunk] = [:]
    }

    let grid: StemChunkGrid
    /// Stems the model produces (not the residual).
    let stemNames: [String]
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(grid: StemChunkGrid, stemNames: [String]) {
        self.grid = grid
        self.stemNames = stemNames
    }

    func configure(sampleRate: Double, plan: StemChannelPlan) {
        state.withLock {
            if $0.sampleRate != sampleRate || $0.plan != plan { $0.chunks.removeAll() }
            $0.sampleRate = sampleRate
            $0.plan = plan
        }
    }

    func insert(_ chunk: Chunk, index: Int) {
        state.withLock { $0.chunks[index] = chunk }
    }

    func contains(_ index: Int) -> Bool { state.withLock { $0.chunks[index] != nil } }

    var chunkIndices: Set<Int> { state.withLock { Set($0.chunks.keys) } }

    func covers(_ start: Double, _ end: Double) -> Bool {
        guard let range = grid.chunks(covering: start, end) else { return false }
        return state.withLock { state in range.allSatisfy { state.chunks[$0] != nil } }
    }

    func keep(_ range: ClosedRange<Int>) {
        state.withLock { $0.chunks = $0.chunks.filter { range.contains($0.key) } }
    }

    func removeAll() { state.withLock { $0.chunks.removeAll() } }

    /// Crossfaded stems for `frames` from `pts`, or nil unless all covering chunks are ready in the matching format.
    func stems(pts: Double, frames: Int, format: AVAudioFormat) -> (plan: StemChannelPlan, stems: [String: [Int: [Float]]])? {
        guard frames > 0 else { return nil }
        let rate = format.sampleRate
        guard rate > 0 else { return nil }
        let first = Int((pts * rate).rounded())
        guard let range = grid.chunks(coveringSamples: first, count: frames, rate: rate) else { return nil }
        let found: (StemChannelPlan, [Chunk])? = state.withLock { state in
            guard state.sampleRate == rate, let plan = state.plan,
                plan.groups.joined().count + plan.residual.count == Int(format.channelCount),
                (plan.groups.flatMap { $0 } + plan.residual).allSatisfy({ (0..<Int(format.channelCount)).contains($0) })
            else { return nil }
            var chunks: [Chunk] = []
            for index in range {
                guard let chunk = state.chunks[index] else { return nil }
                chunks.append(chunk)
            }
            return (plan, chunks)
        }
        guard let (plan, chunks) = found else { return nil }

        // One covering chunk has weight 1 everywhere; skip weights and temporary arrays on the audio worker.
        if chunks.count == 1, let chunk = chunks.first {
            let offset = first - chunk.firstSample
            guard offset >= 0, offset + frames <= chunk.count else { return nil }
            return (plan, chunk.stems.mapValues { channels in
                channels.mapValues { Self.unpacked($0[offset..<(offset + frames)]) }
            })
        }
        let channels = plan.groups.flatMap { $0 }
        var weightSum = [Float](repeating: 0, count: frames)
        var sums: [String: [Int: [Float]]] = [:]
        for stem in stemNames {
            sums[stem] = Dictionary(uniqueKeysWithValues: channels.map { ($0, [Float](repeating: 0, count: frames)) })
        }
        for chunk in chunks {
            let lower = max(first, chunk.firstSample)
            let upper = min(first + frames, chunk.firstSample + chunk.count)
            guard upper > lower else { continue }
            let span = upper - lower
            let offset = lower - first, inChunk = lower - chunk.firstSample
            let weights = (0..<span).map { grid.weight(at: Double(inChunk + $0) / rate) }
            weightSum.withUnsafeMutableBufferPointer { w in
                vDSP_vadd(w.baseAddress! + offset, 1, weights, 1, w.baseAddress! + offset, 1, vDSP_Length(span))
            }
            for (stem, byChannel) in chunk.stems {
                for (channel, samples) in byChannel {
                    guard var sum = sums[stem]?[channel] else { continue }
                    let part = Self.unpacked(samples[inChunk..<(inChunk + span)])
                    sum.withUnsafeMutableBufferPointer { s in
                        part.withUnsafeBufferPointer { x in
                            vDSP_vma(x.baseAddress!, 1, weights, 1, s.baseAddress! + offset, 1,
                                     s.baseAddress! + offset, 1, vDSP_Length(span))
                        }
                    }
                    sums[stem]?[channel] = sum
                }
            }
        }
        // Every sample must be covered; a gap means the grid and the chunks disagree.
        guard !weightSum.contains(where: { $0 <= 0 }) else { return nil }
        for stem in stemNames {
            for channel in channels {
                guard let sum = sums[stem]?[channel] else { continue }
                var normalised = [Float](repeating: 0, count: frames)
                vDSP_vdiv(weightSum, 1, sum, 1, &normalised, 1, vDSP_Length(frames))
                sums[stem]?[channel] = normalised
            }
        }
        return (plan, sums)
    }
}
