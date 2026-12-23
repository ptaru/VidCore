import Accelerate
@preconcurrency import AVFoundation
import Foundation
import MediaCore
import os

/// One timeline per mix request; worker records covered buffers and UI reads media times under the lock, never PCM.
struct StemFadeTimeline: Sendable {
    let id = UUID()
    let stem: String
    private struct Span: Sendable {
        let pts: Double
        let offset: Double
        let fade: StemFade
        let duration: Double
    }
    private let spans = OSAllocatedUnfairLock(initialState: [Span]())

    func record(_ fade: StemFade, pts: Double, offset: Double, duration: Double) {
        spans.withLock { spans in
            spans.append(Span(pts: pts, offset: offset, fade: fade, duration: duration))
        }
    }

    /// Nil before the first covered buffer. A gap between buffers plays the original mix.
    func sample(at time: Double) -> (gain: Float, finished: Bool)? {
        guard let span = spans.withLock({ $0.last { $0.pts <= time } }) else { return nil }
        let elapsed = span.offset + (time - span.pts)
        if span.offset + span.duration < span.fade.end && time >= span.pts + span.duration {
            return (1, false)
        }
        return (span.fade.gain(at: elapsed), elapsed >= span.fade.end)
    }
}

public struct StemMixConfiguration: Sendable {
    public let store: StemStore
    public let levels: StemLevels
    /// Name of the residual stem, whose level applies to everything the model does not separate.
    public let residual: String?

    var timeline: StemFadeTimeline?
    var fadingIn: String? { timeline?.stem }

    public init(store: StemStore, levels: StemLevels, residual: String?, fadingIn: String? = nil) {
        timeline = fadingIn.map { StemFadeTimeline(stem: $0) }
        self.store = store
        self.levels = levels
        self.residual = residual
    }
}

/// Applies stem levels before the renderer; unready or unseparated mixes play unchanged, stems fade over `fade`.
/// A value kept by `PlaybackWorker` and mixed statically, staying outside its isolation region and sendable.
struct StemMixer: Sendable {
    static let fade = 0.08

    private(set) var configuration: StemMixConfiguration
    struct Position: Sendable {
        var envelope: StemFade?
        var queuedEnd: Double?
        /// 0 plays the original mix, 1 the stems.
        var wet: Float = 0
        var elapsed: Double = 0
    }
    var position = Position()

    init(_ configuration: StemMixConfiguration) {
        self.configuration = configuration
        position.envelope = configuration.fadingIn.map { StemFade(target: configuration.levels.gain($0)) }
    }

    mutating func update(_ configuration: StemMixConfiguration) {
        guard configuration.store === self.configuration.store else {
            self = StemMixer(configuration)
            return
        }
        // A tap during the opening fade reverses from the last mixed gain.
        position.envelope = configuration.fadingIn.map { stem in
            let target = configuration.levels.gain(stem)
            guard target == 1 else { return StemFade(target: target) }
            let previous = self.configuration.fadingIn == stem ? position.envelope?.gain(at: position.elapsed) : nil
            return StemFade(target: 1, from: previous ?? self.configuration.levels.gain(stem), delay: 0)
        }
        position.elapsed = 0
        self.configuration = configuration
    }

    /// Resets for a seek: ready stems apply at once (seek is already a break), otherwise mix plays and fades in.
    mutating func reset() {
        position.wet = 1
        position.queuedEnd = nil
    }

    /// Mixes `frames` in place, carrying the crossfade level across calls in `position`.
    static func mix(_ frames: [(AVAudioPCMBuffer, Double)], configuration: StemMixConfiguration, position: inout Position) {
        for (buffer, pts) in frames {
            process(buffer, pts: pts, configuration: configuration, position: &position)
        }
    }

    /// Splits out audio removed at zero gain (recovery ramp too); uncovered audio stays on main, silence on vocals.
    static func split(_ buffer: AVAudioPCMBuffer, pts: Double, stem: String,
                      configuration: StemMixConfiguration, position: inout Position) -> AVAudioPCMBuffer? {
        guard !buffer.format.isInterleaved, let backing = buffer.floatChannelData,
              let voice = buffer.copy() as? AVAudioPCMBuffer, let samples = voice.floatChannelData else {
            process(buffer, pts: pts, configuration: configuration, position: &position)
            return nil
        }
        process(buffer, pts: pts, configuration: configuration, position: &position, isolating: stem)
        for channel in 0..<Int(buffer.format.channelCount) {
            vDSP_vsub(backing[channel], 1, samples[channel], 1, samples[channel], 1, vDSP_Length(buffer.frameLength))
        }
        return voice
    }

    private static func process(
        _ buffer: AVAudioPCMBuffer, pts: Double, configuration: StemMixConfiguration, position: inout Position, isolating: String? = nil
    ) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let data = buffer.floatChannelData, buffer.format.sampleRate > 0 else { return }
        position.queuedEnd = pts + Double(frames) / buffer.format.sampleRate
        // Nothing separated here, so nothing to fade from: the mix plays as decoded.
        guard let (plan, stems) = configuration.store.stems(pts: pts, frames: frames, format: buffer.format) else {
            position.wet = 0
            return
        }
        let startWet = position.wet
        let step = Float(1 / (Self.fade * buffer.format.sampleRate))
        let ramp: (Int) -> Float = { i in min(1, startWet + step * Float(i + 1)) }
        var levels = configuration.levels
        if let isolating { levels.gains[isolating] = 0 }
        let residualGain = configuration.residual.map { levels.gain($0) } ?? 1

        // Count only covered audio: loading/initial re-seek must not consume fade; later seeks use the short ramp.
        let start = position.elapsed
        let rate = buffer.format.sampleRate
        let fade = isolating == nil ? position.envelope : nil
        let fading = fade == nil ? nil : configuration.fadingIn
        let fadeResidual = fading != nil && fading == configuration.residual

        for group in plan.groups {
            for channel in group {
                var arrays: [[Float]] = []
                var deltas: [Float] = []
                var fadeIndex: Int?
                for (stem, byChannel) in stems {
                    guard let samples = byChannel[channel] else { continue }
                    let delta = levels.gain(stem) - residualGain
                    guard delta != 0 || stem == fading || fadeResidual else { continue }
                    if stem == fading { fadeIndex = arrays.count }
                    arrays.append(samples)
                    deltas.append(delta)
                }
                if startWet == 1, fade == nil {
                    // The steady mix is linear. Keep per-sample gain work on the ramps.
                    let output = data[channel]
                    let count = vDSP_Length(frames)
                    if residualGain != 1 {
                        var gain = residualGain
                        vDSP_vsmul(output, 1, &gain, output, 1, count)
                    }
                    for i in arrays.indices {
                        var delta = deltas[i]
                        vDSP_vsma(arrays[i], 1, &delta, output, 1, output, 1, count)
                    }
                    continue
                }
                withPointers(arrays) { pointers in
                    if let fade, fadeResidual || fadeIndex != nil {
                        // Vary only the selected stem, preserving any existing panel mix.
                        StemMix.applyFade(to: data[channel], count: frames, residualGain: residualGain,
                                          stems: zip(deltas, pointers).map { (delta: $0.0, samples: $0.1) },
                                          index: fadeIndex, wet: ramp,
                                          gain: { fade.gain(at: start + Double($0) / rate) })
                        return
                    }
                    StemMix.apply(to: data[channel], count: frames, residualGain: residualGain,
                                  stems: zip(deltas, pointers).map { (delta: $0.0, samples: $0.1) }, wet: ramp)
                }
            }
        }
        for channel in plan.residual where residualGain != 1 {
            if fadeResidual, let fade {
                StemMix.applyFade(to: data[channel], count: frames, residualGain: residualGain,
                                  stems: [], index: nil, wet: ramp,
                                  gain: { fade.gain(at: start + Double($0) / rate) })
            } else {
                StemMix.applyResidual(to: data[channel], count: frames, residualGain: residualGain, wet: ramp)
            }
        }
        position.wet = ramp(frames - 1)
        if let fade = position.envelope {
            let duration = Double(frames) / rate
            configuration.timeline?.record(fade, pts: pts, offset: start, duration: duration)
            position.elapsed += duration
            if position.elapsed >= fade.end { position.envelope = nil }
        }
    }

    private static func withPointers<R>(_ arrays: [[Float]], _ body: ([UnsafePointer<Float>]) -> R) -> R {
        func recurse(_ index: Int, _ collected: [UnsafePointer<Float>]) -> R {
            guard index < arrays.count else { return body(collected) }
            return arrays[index].withUnsafeBufferPointer { recurse(index + 1, collected + [$0.baseAddress!]) }
        }
        return recurse(0, [])
    }
}
