import AVFoundation
import os
import Foundation
import MediaCore

/// Core Audio's `ec+3` (Atmos) decoder is unregistered until AVPlayer prepares an Atmos item;
/// until then AVSampleBufferAudioRenderer plays only the `ec-3` channel bed. Register it by
/// handing a temporary MP4 of the stream's own packets to a silent AVPlayer. JOC streams only;
/// failed attempts retry so a plain E-AC-3 file opened first cannot block a later Atmos file.
enum AtmosDecoderActivation {
    /// `ec+3`: E-AC-3 with Joint Object Coding.
    static let formatID: AudioFormatID = EAC3.atmosFormatID

    private struct State {
        var inFlight: Task<Void, Never>?
        var failures = 0
    }

    /// Failed attempts allowed per process before falling back to the channel bed for good.
    private static let maxFailures = 3
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var isAvailable: Bool {
        var description = AudioComponentDescription(
            componentType: kAudioDecoderComponentType, componentSubType: formatID,
            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        return AudioComponentFindNext(nil, &description) != nil
    }

    /// Starts registering the decoder in the background, using packets from an Atmos stream.
    static func start(using samples: [CMSampleBuffer]) {
        _ = attempt(using: samples)
    }

    /// Registers the decoder if needed, joining an attempt already under way.
    static func activate(using samples: [CMSampleBuffer]) async {
        await attempt(using: samples)?.value
    }

    private static func attempt(using samples: [CMSampleBuffer]) -> Task<Void, Never>? {
        guard !isAvailable else { return nil }
        let samples = UncheckedSamples(buffers: samples)
        return state.withLock { state -> Task<Void, Never>? in
            if let task = state.inFlight { return task }
            guard !samples.buffers.isEmpty, state.failures < maxFailures else { return nil }
            let task = Task.detached(priority: .userInitiated) {
                let registered = await register(using: samples.buffers)
                Self.state.withLock { state in
                    state.inFlight = nil
                    if !registered { state.failures += 1 }
                }
            }
            state.inFlight = task
            return task
        }
    }

    private struct UncheckedSamples: @unchecked Sendable {
        let buffers: [CMSampleBuffer]
    }

    private static func register(using samples: [CMSampleBuffer]) async -> Bool {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("atmos-activation-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        guard await writeProbe(samples, to: url) else {
            NSLog("AtmosDecoderActivation: could not write probe file")
            return false
        }

        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        player.volume = 0
        player.isMuted = true
        let deadline = ContinuousClock.now + .seconds(2)
        while !isAvailable, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        player.replaceCurrentItem(with: nil)
        guard isAvailable else {
            NSLog("AtmosDecoderActivation: Atmos decoder did not register; playing the channel bed")
            return false
        }
        return true
    }

    private static func writeProbe(_ samples: [CMSampleBuffer], to url: URL) async -> Bool {
        guard let format = CMSampleBufferGetFormatDescription(samples[0]),
            let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4)
        else { return false }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        let start = CMSampleBufferGetPresentationTimeStamp(samples[0])
        writer.startSession(atSourceTime: start)
        for sample in samples where input.isReadyForMoreMediaData {
            guard input.append(sample) else { break }
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }
}
