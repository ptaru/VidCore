import AVFoundation

/// Owned by PlaybackWorker; replacing it retires observers so old-timeline notifications can't change playback.
struct SpatialRouteState {
    var spatialSession = UUID()
    var spatialRoute: SpatialOutputRoute?
    var spatialPreference = TrueHDLayout.seven.rawValue
    var routeObservation: SpatialRouteObservation?
    var routeRefresh: Task<Void, Never>?
    var wakePending = false
}

extension PlaybackWorker {
    func spatialStatistics() -> TrueHDSpatialStatistics? {
        spatial?.statistics(route: routeState.spatialRoute, automatic: routeState.spatialPreference == TrueHDLayout.automatic)
    }

    func hasSpatialSession(_ id: UUID) -> Bool {
        id == routeState.spatialSession && spatial != nil && !isPausedForSeek
    }

    private func observeSpatialRoute() {
        let id = routeState.spatialSession
        routeState.routeObservation = SpatialRouteObservation(device: routeState.spatialRoute?.device) { [weak self] wake in
            Task { await self?.scheduleRouteRefresh(session: id, wake: wake) }
        }
    }

    private func scheduleRouteRefresh(session: UUID, wake: Bool) {
        guard hasSpatialSession(session) else { return }
        routeState.wakePending = routeState.wakePending || wake
        routeState.routeRefresh?.cancel()
        routeState.routeRefresh = Task { [weak self] in
            // Core Audio can publish the default device, layout and rate separately.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.refreshSpatialRoute(session: session)
        }
    }

    private func refreshSpatialRoute(session: UUID) async {
        guard hasSpatialSession(session), let spatial, let output = audioOutput as? SystemAudioRenderer else { return }
        guard !Task.isCancelled else { return }
        routeState.routeRefresh = nil
        guard let current = SpatialOutputRoute.current() else {
            // A disconnected device can return with the same UID and object ID.
            routeState.wakePending = true
            return
        }
        let previous = routeState.spatialRoute
        guard routeState.wakePending || previous != current else { return }
        let wake = routeState.wakePending
        routeState.wakePending = false
        routeState.spatialRoute = current
        if previous?.device != current.device { observeSpatialRoute() }
        let before = TrueHDLayout.resolve(routeState.spatialPreference, for: previous)
        let after = TrueHDLayout.resolve(routeState.spatialPreference, for: current)
        if before != after && spatial.format.description.audioStreamBasicDescription?.mChannelsPerFrame != UInt32(after.rawValue) {
            // A different APAC format needs a fresh major sync and new timeline.
            await delegate?.workerDidChangeSpatialLayout(session: session)
        } else {
            await output.refreshSpatialRoute(current, format: spatial.format, wake: wake)
        }
    }

    @available(macOS 26, *)
    func startSpatial(codec: SpatialCodec, floor: Double?, first: FFmpegDemuxerPacket?) throws {
        routeState.spatialPreference = TrueHDLayout.preference
        routeState.spatialRoute = SpatialOutputRoute.current()
        let layout = TrueHDLayout.resolve(routeState.spatialPreference, for: routeState.spatialRoute)
        if codec == .dtsX, let first, first.presentationTime.isFinite {
            try SpatialAudioSession.probeDTS(first.data, layout: layout)
        }
        spatial = try SpatialAudioSession(floor: floor, layout: layout, codec: codec)
        observeSpatialRoute()
    }
}

/// Worker-owned source batches for PCM recovery, including encoder input; keep 0.5 s before the clock for TrueHD major sync and DTS history.
struct SpatialSourceHistory {
    private var batches: [(packets: [FFmpegDemuxerPacket], bytes: Int64)] = []
    private var bytes: Int64 = 0
    private(set) var count = 0
    var packets: [FFmpegDemuxerPacket] { batches.flatMap(\.packets) }

    mutating func append(_ batch: [FFmpegDemuxerPacket], playhead: Double?) {
        guard !batch.isEmpty else { return } // Encoder drain can still fail at EOF.
        let size = batch.reduce(Int64(0)) { $0 + max(0, $1.size) }
        batches.append((batch, size))
        bytes += size
        count += batch.count
        // Keep the current batch even if it alone exceeds the budget.
        while batches.count > 1 {
            let end = batches[0].packets.last!.presentationTime
            let expired = playhead.map { $0.isFinite && end < $0 - 0.5 } ?? false
            guard expired || count > 8192 || bytes > 16 * 1024 * 1024 else { break }
            let removed = batches.removeFirst()
            bytes -= removed.bytes
            count -= removed.packets.count
        }
    }
}
