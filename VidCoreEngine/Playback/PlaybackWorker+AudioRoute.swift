import Foundation

extension PlaybackWorker {
    func noteAudioRoute(decoded: Bool) async {
        guard decoded != reportedDecodedAudio else { return }
        reportedDecodedAudio = decoded
        await delegate?.workerDidRouteAudio(decoded: decoded)
    }

    func routeToReceiver(_ batch: [FFmpegDemuxerPacket], decoder: MediaDecoder) async -> Bool {
        guard karaokeClock == nil, stemMixer == nil, let source = decoder.bitstreamSource(for: batch) else {
            if bitstreamSource != nil {
                bitstreamSource = nil
                await audioOutput.stopBitstream()
            }
            return false
        }
        if bitstreamSource != nil, await audioOutput.bitstreamNeedsReroute() {
            // The receiver went away or the default output changed: try the current device.
            bitstreamSource = nil
            rejectedBitstreamSource = nil
            await audioOutput.stopBitstream()
        }
        if rejectedBitstreamSource != nil, BitstreamAudioOutput.currentOutputDevice != rejectedBitstreamDevice {
            rejectedBitstreamSource = nil
        }
        if source != bitstreamSource {
            guard source != rejectedBitstreamSource else { return false }
            if await audioOutput.prepareBitstream(source) {
                bitstreamSource = source
            } else {
                bitstreamSource = nil
                rejectedBitstreamSource = source
                rejectedBitstreamDevice = BitstreamAudioOutput.currentOutputDevice
                return false
            }
        }

        let packets = decoder.bitstreamPackets(batch)
        guard !packets.isEmpty else { return true }
        guard await audioOutput.waitUntilReady(), !Task.isCancelled else { return true }
        await audioOutput.enqueueBitstream(packets)
        if !hasSignaledAudio {
            hasSignaledAudio = true
            await delegate?.workerDidDetectAudio()
        }
        for packet in packets where packet.presentationTime.isFinite {
            let duration = max(0, packet.durationSeconds)
            recordPresentationEnd(packet.presentationTime + duration)
            if !audioPrimed { primedAudioDuration += duration }
        }
        if !audioPrimed, primedAudioDuration >= 0.10 {
            audioPrimed = true
            checkPrimeSatisfied()
        }
        return true
    }
}
