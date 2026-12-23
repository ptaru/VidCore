import Foundation
import MediaExtension
import CoreMedia
import MKV
import OSLog

/// Sendable: position/snapshot/prepared view/timing fallbacks under `stateLock`, operation queue under
/// `operationChainLock`;
/// sequential fields only by FIFO operations handing off through `operationChainLock`; rest set in `init`.
final class SampleCursor: NSObject, MESampleCursor, @unchecked Sendable {
    private static let stepTraceLogger = Logger(subsystem: MediaReaderLog.subsystem, category: "SampleCursor.StepTrace")

    private struct CursorExpansionPolicy {
        let maxAttempts: Int
        let forceReloadOnStallAttempt: Int
    }

    private struct CursorState {
        let preparedView: PreparedCursorView?
        let snapshot: MKVCursorCacheSnapshot
        var reachesTrackHead: Bool { snapshot.reachesTrackHead }
        var reachesTrackTail: Bool { snapshot.reachesTrackTail }
        var revision: Int { snapshot.revision }
        var samples: [MKVSampleModel] { snapshot.samples }
        var decodeTimelineByDecodeIndex: [Double] { snapshot.decodeTimelineByDecodeIndex }
        var presentationOrderDecodeIndices: [Int] { snapshot.presentationOrderDecodeIndices }
        var presentationPositionByDecodeIndex: [Int] { snapshot.presentationPositionByDecodeIndex }
        var presentationPTSByPosition: [Double] { snapshot.presentationPTSByPosition }
        var prefixMaxPTS: [Double] { snapshot.prefixMaxPTS }
        var suffixMinPTS: [Double] { snapshot.suffixMinPTS }
        var currentIndex: Int

        var sampleCount: Int { samples.count }
        var hasSamples: Bool { !samples.isEmpty }
    }

    private struct ExpansionIntent {
        let timeline: MediaSampleCoverageTimeline
        let targetSeconds: Double?

        let forceWindowReload: Bool
        let continuationDirection: SeekContinuationDirection?
        var operationID: String? = nil
        var remainingCount: Int64? = nil
        var targetSelection: SeekTargetSelection = .floor
    }

    private static let nextIdentity = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static func makeIdentity() -> String {
        let identity = nextIdentity.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        return String(identity)
    }
    private let cursorID = SampleCursor.makeIdentity()
    private var observationToken: SequentialObservationToken?

    // Serialized mutation state. A copy must establish its own sequential streak.
    private var sequentialDirection: SeekContinuationDirection?
    private var sequentialKey: Int64?
    private var sequentialSeconds: Double?
    private var sequentialStreak = 0
    private var lastSequentialReport: Double?
    let trackReader: any SampleCursorTrack
    private(set) var preparedView: PreparedCursorView?
    private var diagnostics: ReaderDiagnostics? { trackReader.cursorHost?.diagnostics }
    private var _currentIndex: Int
    var currentIndex: Int {
        get { withStateLock { _currentIndex } }
        set { withStateLock { _currentIndex = newValue } }
    }

    private let isOpus: Bool
    private let usesSampleClock: Bool
    private let timescale: CMTimeScale
    private let frameDuration: Int64
    private let samplesPerFrame: Int
    private let cursorSession: (any SampleCursorSession)?
    private var snapshot: MKVCursorCacheSnapshot
    private var reachesTrackHead: Bool { snapshot.reachesTrackHead }
    private var reachesTrackTail: Bool { snapshot.reachesTrackTail }
    private var samples: [MKVSampleModel] { snapshot.samples }
    private var decodeTimelineByDecodeIndex: [Double] { snapshot.decodeTimelineByDecodeIndex }
    private var prefixMaxPTS: [Double] { snapshot.prefixMaxPTS }
    private var suffixMinPTS: [Double] { snapshot.suffixMinPTS }
    private var lastKnownPresentationSeconds: Double
    private var lastKnownDecodeSeconds: Double
    private var lastKnownDurationSeconds: Double
    private var loggedInvalidPresentationTiming = false
    private var loggedInvalidDecodeTiming = false
    private var loggedInvalidDurationTiming = false
    private var loggedNonComparablePresentationTime = false
    private var loggedNonComparableDecodeTime = false
    private var loggedNonComparableDurationTime = false
    private let stateLock = NSRecursiveLock()
    private let operationChainLock = NSLock()
    /// Sendable: dequeued under `operationChainLock` and run once by the FIFO owner.
    private struct QueuedOperation: @unchecked Sendable {
        let immediate: (() -> Bool)?
        let perform: () async -> Void
    }
    private var pendingOperations: [QueuedOperation?] = []
    private var pendingOperationHead = 0
    private var operationRunning = false
    private var expansionPolicy: CursorExpansionPolicy {
        CursorExpansionPolicy(
            maxAttempts: 3,
            forceReloadOnStallAttempt: 2
        )
    }

    init(
        trackReader: any SampleCursorTrack,
        startIndex: Int,
        cursorSession: (any SampleCursorSession)? = nil,
        initialCache: MediaCursorCacheSnapshot? = nil,
        preparedView: PreparedCursorView? = nil
    ) {
        self.trackReader = trackReader
        self.isOpus = trackReader.latestTrackModel.codec == "A_OPUS"
        self.usesSampleClock = trackReader.latestTrackModel.audioSampleClock != nil
        self.timescale = max(1, CMTimeScale(trackReader.timescaleValue))
        self.frameDuration = trackReader.frameDurationValue
        self.samplesPerFrame = trackReader.samplesPerFrameValue
        self.cursorSession = cursorSession
        self.observationToken = SequentialObservationToken(id: cursorID, track: trackReader.modelIndex)

        let snapshot = initialCache ?? trackReader.cursorCacheSnapshot()
        self.preparedView = preparedView ?? (try? trackReader.prepareCursorView(snapshot))
        self.snapshot = snapshot
        if !snapshot.samples.isEmpty {
            let initialIndex = max(0, min(startIndex, snapshot.samples.count - 1))
            self.lastKnownPresentationSeconds = snapshot.samples[initialIndex].pts
            self.lastKnownDecodeSeconds = snapshot.decodeTimelineByDecodeIndex[initialIndex]
            self.lastKnownDurationSeconds = max(0.001, snapshot.samples[initialIndex].duration ?? 0.001)
        } else {
            self.lastKnownPresentationSeconds = 0
            self.lastKnownDecodeSeconds = 0
            self.lastKnownDurationSeconds = 0.001
        }

        let decodeCount = snapshot.samples.count
        if decodeCount > 0 {
            self._currentIndex = max(0, min(startIndex, decodeCount - 1))
        } else {
            self._currentIndex = 0
        }
        super.init()
    }

    deinit {
        if let token = observationToken {
            trackReader.cursorHost?.cursorMailbox?.submit(token.event(kind: .terminalEnd))
        }
    }

    private func endSequentialObservation() {
        sequentialStreak = 0; lastSequentialReport = nil
        sequentialDirection = nil; sequentialKey = nil; sequentialSeconds = nil
        if let token = observationToken {
            trackReader.cursorHost?.cursorMailbox?.submit(token.event(kind: .end))
        }
    }

    private func submitSequentialObservation(offset: Int64, seconds: Double, direction: SeekContinuationDirection) {
        guard let token = observationToken else { return }
        diagnostics?.record("lookaheadObservation")
        trackReader.cursorHost?.cursorMailbox?.submit(token.event(offset: offset, seconds: seconds, direction: direction))
    }

    private func stepTimeWithinPublishedWindow(delta: CMTime, timeline: MediaSampleCoverageTimeline,
        completionHandler: (CMTime, Bool, Error?) -> Void) -> Bool {
        guard withStateLock({ preparedView != nil }) else { return false }
        guard delta.isNumeric, delta.seconds.isFinite else {
            completionHandler(timeline == .decode ? decodeTimeStamp : presentationTimeStamp, false, MEError(.invalidParameter))
            return true
        }
        if delta == .zero {
            let current: CMTime? = withStateLock {
                guard let view = preparedView else { return nil }
                return timeline == .decode ? view.projection.records[_currentIndex].dts : view.projection.records[_currentIndex].pts
            }
            guard let current else { return false }
            endSequentialObservation()
            diagnostics?.record("localTimeStep")
            completionHandler(current, false, nil)
            return true
        }
        var invalidTarget = false
        let result: (CMTime, Bool)? = withStateLock {
            guard let view = preparedView else { return nil }
            let initial = timeline == .decode ? view.projection.records[_currentIndex].dts : view.projection.records[_currentIndex].pts
            let target = initial + delta
            guard target.seconds.isFinite else { invalidTarget = true; return nil }
            let state = CursorState(preparedView: view, snapshot: view.snapshot, currentIndex: _currentIndex)
            guard let (index, pinned) = timeStepDestination(target: target, forward: delta.seconds >= 0,
                                                            timeline: timeline, in: state) else { return nil }
            guard view.analysis.navigationEvidence.provesTraversal(from: _currentIndex, to: index) else { return nil }
            _currentIndex = index
            refreshLastKnownTimingLocked()
            return (timeline == .decode ? view.projection.records[index].dts : view.projection.records[index].pts, pinned)
        }
        if invalidTarget {
            completionHandler(timeline == .decode ? decodeTimeStamp : presentationTimeStamp, false, MEError(.invalidParameter))
            return true
        }
        guard let result else { return false }
        endSequentialObservation()
        diagnostics?.record("localTimeStep")
        completionHandler(result.0, result.1, nil)
        return true
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    // One FIFO owns mutations and completions (including reentrant callbacks); proven local ops run inline,
    // suspended refills retain ownership.
    private func enqueueSerializedOperation(immediate: (() -> Bool)? = nil,
                                            _ operation: @escaping () async -> Void) {
        operationChainLock.lock()
        pendingOperations.append(.init(immediate: immediate, perform: operation))
        let start = !operationRunning
        operationRunning = true
        operationChainLock.unlock()
        if start { drainOperations() }
    }

    private func drainOperations() {
        while true {
            operationChainLock.lock()
            guard pendingOperationHead < pendingOperations.count else {
                pendingOperations.removeAll(keepingCapacity: true)
                pendingOperationHead = 0
                operationRunning = false
                operationChainLock.unlock()
                return
            }
            let operation = pendingOperations[pendingOperationHead]!
            pendingOperations[pendingOperationHead] = nil
            pendingOperationHead += 1
            if pendingOperationHead >= 64, pendingOperationHead >= pendingOperations.count / 2 {
                pendingOperations.removeFirst(pendingOperationHead)
                pendingOperationHead = 0
            }
            operationChainLock.unlock()
            if operation.immediate?() == true { continue }
            Task {
                await MediaReaderLog.$mode.withValue(self.trackReader.cursorHost?.diagnosticsMode ?? .defaultMode) {
                    await operation.perform()
                }
                self.drainOperations()
            }
            return
        }
    }

    private func captureCursorState() -> CursorState {
        withStateLock {
            CursorState(
                preparedView: preparedView,
                snapshot: snapshot,
                currentIndex: _currentIndex
            )
        }
    }

    private func commitCursorState(_ state: CursorState) {
        withStateLock {
            preparedView = state.preparedView
            snapshot = state.snapshot
            if state.samples.isEmpty {
                _currentIndex = 0
            } else {
                _currentIndex = max(0, min(state.currentIndex, state.samples.count - 1))
            }
            refreshLastKnownTimingLocked()
        }
    }

    private func refreshLastKnownTimingLocked() {
        guard !samples.isEmpty else { return }
        let index = max(0, min(_currentIndex, samples.count - 1))
        let pts = samples[index].pts
        if pts.isFinite {
            lastKnownPresentationSeconds = pts
        }
        let dts = decodeTimelineByDecodeIndex[index]
        if dts.isFinite {
            lastKnownDecodeSeconds = dts
        }
        if let duration = samples[index].duration, duration.isFinite, duration > 0 {
            lastKnownDurationSeconds = duration
        }
    }

    private func fallbackPresentationTimestamp() -> CMTime {
        let fallbackSeconds = withStateLock { lastKnownPresentationSeconds }
        return normalizedPresentationTimestamp(seconds: fallbackSeconds, sampleIndex: nil)
    }

    private func fallbackDecodeTimestamp() -> CMTime {
        let fallbackSeconds = withStateLock { lastKnownDecodeSeconds }
        return normalizedDecodeTimestamp(seconds: fallbackSeconds, sampleIndex: nil)
    }

    private func fallbackSampleDuration() -> CMTime {
        let fallbackSeconds = withStateLock { lastKnownDurationSeconds }
        return normalizedSampleDuration(seconds: fallbackSeconds, sampleIndex: nil)
    }

    private static func isComparableTime(_ value: CMTime) -> Bool {
        value.isValid
            && !value.isIndefinite
            && value != .positiveInfinity
            && value != .negativeInfinity
    }

    private func timingFallbackForContractViolation(surface: String) -> CMTime {
        let fallbackSeconds: Double = withStateLock {
            switch surface {
            case "presentation":
                return lastKnownPresentationSeconds.isFinite ? lastKnownPresentationSeconds : 0
            case "decode":
                return lastKnownDecodeSeconds.isFinite ? lastKnownDecodeSeconds : 0
            default:
                return max(lastKnownDurationSeconds, 0.001)
            }
        }
        let candidate = CMTime(seconds: fallbackSeconds, preferredTimescale: timescale)
        if Self.isComparableTime(candidate) {
            return candidate
        }
        return CMTime(seconds: 0, preferredTimescale: max(timescale, 1))
    }

    private func enforceComparableTimingContract(
        _ candidate: CMTime,
        surface: String,
        sampleIndex: Int?
    ) -> CMTime {
        guard Self.isComparableTime(candidate) else {
            withStateLock {
                let alreadyLogged: Bool
                switch surface {
                case "presentation":
                    alreadyLogged = loggedNonComparablePresentationTime
                    loggedNonComparablePresentationTime = true
                case "decode":
                    alreadyLogged = loggedNonComparableDecodeTime
                    loggedNonComparableDecodeTime = true
                default:
                    alreadyLogged = loggedNonComparableDurationTime
                    loggedNonComparableDurationTime = true
                }
                if !alreadyLogged {
                    Self.stepTraceLogger.error(
                        "timingContractViolation trackID=\(self.trackReader.trackID, privacy: .public) surface=\(surface, privacy: .public) sampleIndex=\(sampleIndex ?? -1, privacy: .public) candidate=\(String(describing: candidate), privacy: .public) timescale=\(self.timescale, privacy: .public)"
                    )
                }
            }

            #if DEBUG
            assertionFailure(
                "Timing contract violated trackID=\(trackReader.trackID) surface=\(surface) sampleIndex=\(sampleIndex ?? -1) candidate=\(candidate)"
            )
            #endif

            return timingFallbackForContractViolation(surface: surface)
        }

        return candidate
    }

    private func sanitizedPresentationSeconds(_ raw: Double) -> Double {
        withStateLock {
            guard raw.isFinite else {
                if !loggedInvalidPresentationTiming {
                    loggedInvalidPresentationTiming = true
                    Self.stepTraceLogger.error(
                        "Invalid presentation seconds encountered for trackID=\(self.trackReader.trackID, privacy: .public). Falling back to last known presentation timestamp."
                    )
                }
                return lastKnownPresentationSeconds.isFinite ? lastKnownPresentationSeconds : 0
            }
            lastKnownPresentationSeconds = raw
            return raw
        }
    }

    private func sanitizedDecodeSeconds(_ raw: Double) -> Double {
        withStateLock {
            guard raw.isFinite else {
                if !loggedInvalidDecodeTiming {
                    loggedInvalidDecodeTiming = true
                    Self.stepTraceLogger.error(
                        "Invalid decode seconds encountered for trackID=\(self.trackReader.trackID, privacy: .public). Falling back to last known decode timestamp."
                    )
                }
                return lastKnownDecodeSeconds.isFinite ? lastKnownDecodeSeconds : 0
            }
            lastKnownDecodeSeconds = raw
            return raw
        }
    }

    private func sanitizedDurationSeconds(_ raw: Double?) -> Double {
        withStateLock {
            if let raw, raw.isFinite, raw > 0 {
                lastKnownDurationSeconds = raw
                return raw
            }
            if !loggedInvalidDurationTiming {
                loggedInvalidDurationTiming = true
                Self.stepTraceLogger.error(
                    "Invalid sample duration encountered for trackID=\(self.trackReader.trackID, privacy: .public). Retaining last published duration."
                )
            }
            return max(lastKnownDurationSeconds, 0.001)
        }
    }

    private func sampleTime(seconds: Double, scale: CMTimeScale) -> CMTime {
        if usesSampleClock {
            return MKVAudioSampleBufferBuilder.time(seconds: seconds, scale: scale)
        }
        return CMTime(seconds: seconds, preferredTimescale: scale)
    }

    private func normalizedPresentationTimestamp(seconds rawSeconds: Double, sampleIndex: Int?) -> CMTime {
        let sanitizedSeconds = sanitizedPresentationSeconds(rawSeconds)
        let candidate = sampleTime(seconds: sanitizedSeconds, scale: timescale)
        return enforceComparableTimingContract(candidate, surface: "presentation", sampleIndex: sampleIndex)
    }

    private func normalizedDecodeTimestamp(seconds rawSeconds: Double, sampleIndex: Int?) -> CMTime {
        let sanitizedSeconds = sanitizedDecodeSeconds(rawSeconds)
        let candidate = sampleTime(seconds: sanitizedSeconds, scale: timescale)
        return enforceComparableTimingContract(candidate, surface: "decode", sampleIndex: sampleIndex)
    }

    private func normalizedSampleDuration(seconds rawSeconds: Double?, sampleIndex: Int?) -> CMTime {
        let sanitizedSeconds = sanitizedDurationSeconds(rawSeconds)
        let candidate = sampleTime(seconds: sanitizedSeconds, scale: timescale)
        return enforceComparableTimingContract(candidate, surface: "duration", sampleIndex: sampleIndex)
    }

    private func state(from snapshot: MediaCursorCacheSnapshot, currentIndex: Int) throws -> CursorState {
        CursorState(
            preparedView: try trackReader.prepareCursorView(snapshot),
            snapshot: snapshot,
            currentIndex: snapshot.samples.isEmpty ? 0 : max(0, min(currentIndex, snapshot.samples.count - 1))
        )
    }

    private func decodeIndexForSampleKey(_ key: Int64, in state: CursorState) -> Int? {
        MKVCursorPositionMath.decodeIndex(forDecodeOrderKey: key, in: state.samples)
    }

    private func approximateStepDurationSeconds(in state: CursorState) -> Double {
        MKVCursorPositionMath.approximateStepDuration(
            sampleDuration: state.hasSamples ? state.samples[state.currentIndex].duration : nil,
            frameDurationNanoseconds: frameDuration,
            isAudio: trackReader.mediaType == kCMMediaType_Audio,
            samplesPerFrame: samplesPerFrame,
            sampleRate: trackReader.sampleRateValue
        )
    }

    private func isSuspiciousDecodeGap(from fromIndex: Int, to toIndex: Int, in state: CursorState) -> Bool {
        if let view = state.preparedView { return !view.analysis.navigationEvidence.provesTraversal(from: fromIndex, to: toIndex) }
        return MKVCursorPositionMath.isSuspiciousDecodeGap(
            samples: state.samples,
            decodeTimeline: state.decodeTimelineByDecodeIndex,
            from: fromIndex,
            to: toIndex,
            fallbackStepSeconds: approximateStepDurationSeconds(in: state)
        )
    }

    private func decodeTimeSeconds(forDecodeIndex decodeIndex: Int, in state: CursorState) -> Double {
        state.decodeTimelineByDecodeIndex[decodeIndex]
    }

    private func decodeTimestamp(for state: CursorState) -> CMTime {
        guard state.hasSamples else { return fallbackDecodeTimestamp() }
        let raw = decodeTimeSeconds(forDecodeIndex: state.currentIndex, in: state)
        return normalizedDecodeTimestamp(seconds: raw, sampleIndex: state.currentIndex)
    }

    private func presentationTimestamp(for state: CursorState) -> CMTime {
        guard state.hasSamples else { return fallbackPresentationTimestamp() }
        let raw = state.samples[state.currentIndex].pts
        return normalizedPresentationTimestamp(seconds: raw, sampleIndex: state.currentIndex)
    }

    private func refreshedState(intent: ExpansionIntent, from state: CursorState) async throws -> (state: CursorState, expanded: Bool) {
        diagnostics?.record("refill")
        let previousFirstKey = state.samples.first?.decodeOrderKey
        let previousLastKey = state.samples.last?.decodeOrderKey
        let preserveKey = state.hasSamples ? state.samples[state.currentIndex].decodeOrderKey : nil
        let preserveAnchorSeconds: Double? = {
            guard state.hasSamples else { return intent.targetSeconds }
            switch intent.timeline {
            case .presentation:
                return state.samples[state.currentIndex].pts
            case .decode:
                return state.decodeTimelineByDecodeIndex[state.currentIndex]
            @unknown default:
                return state.samples[state.currentIndex].pts
            }
        }()

        let snapshot: MediaCursorCacheSnapshot
        if let cursorSession {
            snapshot = try await cursorSession.expand(
                timeline: intent.timeline,
                targetSeconds: intent.targetSeconds,
                snapshotAnchorSeconds: intent.continuationDirection == nil ? intent.targetSeconds : preserveAnchorSeconds,
                forceWindowReload: intent.forceWindowReload,
                continuationDirection: intent.continuationDirection,
                anchorOffset: intent.continuationDirection == nil ? nil : preserveKey,
                operationID: intent.operationID, remainingCount: intent.remainingCount, targetSelection: intent.targetSelection
            )
        } else {
            snapshot = try await trackReader.expandCursorCache(
                timeline: intent.timeline,
                targetSeconds: intent.targetSeconds,
                snapshotAnchorSeconds: intent.continuationDirection == nil ? intent.targetSeconds : preserveAnchorSeconds,
                forceWindowReload: intent.forceWindowReload,
                continuationDirection: intent.continuationDirection, targetSelection: intent.targetSelection
            )
        }
        guard !snapshot.samples.isEmpty else {
            throw MEError(.noSamples)
        }

        var nextState = try self.state(from: snapshot, currentIndex: state.currentIndex)
        var remapReason = "clamped"
        if let preserveKey,
           let remappedIndex = decodeIndexForSampleKey(preserveKey, in: nextState) {
            nextState.currentIndex = remappedIndex
            remapReason = "preserved-sample"
        } else if let preserveAnchorSeconds {
            switch intent.timeline {
            case .presentation:
                nextState.currentIndex = MKVCursorPositionMath.decodeIndex(forPresentationAnchor: preserveAnchorSeconds,
                    direction: intent.continuationDirection,
                    in: snapshot
                )
            case .decode:
                nextState.currentIndex = MKVCursorPositionMath.decodeIndex(forDecodeAnchor: preserveAnchorSeconds,
                    direction: intent.continuationDirection,
                    in: snapshot
                )
            @unknown default:
                nextState.currentIndex = MKVCursorPositionMath.decodeIndex(forPresentationAnchor: preserveAnchorSeconds,
                    direction: intent.continuationDirection,
                    in: snapshot
                )
            }
            remapReason = "anchor-fallback"
        }

        logContinuationExpansionRemap(
            intent: intent,
            preserveKey: preserveKey,
            preserveAnchorSeconds: preserveAnchorSeconds,
            remapReason: remapReason,
            state: nextState
        )

        let newFirstKey = nextState.samples.first?.decodeOrderKey
        let newLastKey = nextState.samples.last?.decodeOrderKey
        let expanded = previousFirstKey != newFirstKey || previousLastKey != newLastKey
        return (nextState, expanded)
    }

    private func logContinuationExpansionRemap(
        intent: ExpansionIntent,
        preserveKey: Int64?,
        preserveAnchorSeconds: Double?,
        remapReason: String,
        state: CursorState? = nil
    ) {
        guard MediaReaderLog.detailed, let direction = intent.continuationDirection else { return }
        let activeState = state ?? withStateLock {
            CursorState(
                preparedView: preparedView,
                snapshot: snapshot,
                currentIndex: _currentIndex
            )
        }
        guard activeState.hasSamples else { return }
        let sample = activeState.samples[activeState.currentIndex]
        let decodeSeconds = activeState.decodeTimelineByDecodeIndex[activeState.currentIndex]
        if (self.trackReader.cursorHost?.diagnosticsMode ?? .defaultMode) == .detailed { MediaReaderLog.seek.debug(
            "[Seek] Cursor Continuation Remap | track: \(self.trackReader.modelIndex, privacy: .public) | timeline: \(String(describing: intent.timeline), privacy: .public) | direction: \(direction.rawValue, privacy: .public) | reason: \(remapReason, privacy: .public) | preserveKey: \(String(describing: preserveKey), privacy: .public) | preserveAnchorSeconds: \(String(describing: preserveAnchorSeconds), privacy: .public) | currentIndex: \(activeState.currentIndex, privacy: .public) | sampleOffset: \(sample.offset, privacy: .public) | samplePTS: \(sample.pts, privacy: .public) | sampleDuration: \(String(describing: sample.duration), privacy: .public) | decodeSeconds: \(decodeSeconds, privacy: .public)"
        ) }
    }

    var currentSampleFormatDescription: CMFormatDescription? {
        trackReader.formatDescription
    }

    // MARK: - Properties

    var presentationTimeStamp: CMTime {
        diagnostics?.record("getter")
        return withStateLock {
            if let view = preparedView { return view.projection.records[_currentIndex].pts }
            guard !samples.isEmpty else {
                return fallbackPresentationTimestamp()
            }
            return normalizedPresentationTimestamp(seconds: samples[_currentIndex].pts, sampleIndex: _currentIndex)
        }
    }

    var decodeTimeStamp: CMTime {
        diagnostics?.record("getter")
        return withStateLock {
            if let view = preparedView { return view.projection.records[_currentIndex].dts }
            guard !samples.isEmpty else {
                return fallbackDecodeTimestamp()
            }
            return normalizedDecodeTimestamp(seconds: decodeTimelineByDecodeIndex[_currentIndex], sampleIndex: _currentIndex)
        }
    }

    var currentSampleDuration: CMTime {
        diagnostics?.record("getter")
        return withStateLock {
            if let view = preparedView { return view.projection.records[_currentIndex].duration }
            guard !samples.isEmpty else {
                return fallbackSampleDuration()
            }
            let sample = samples[_currentIndex]
            let dts = normalizedDecodeTimestamp(seconds: decodeTimelineByDecodeIndex[_currentIndex], sampleIndex: _currentIndex)
            let duration = sample.readerDecodeDuration(from: dts) { sampleTime(seconds: $0, scale: timescale) }
            if duration.isNumeric, duration.value > 0 { return duration }
            return normalizedSampleDuration(seconds: sample.duration, sampleIndex: _currentIndex)
        }
    }

    var syncInfo: AVSampleCursorSyncInfo {
        diagnostics?.record("getter")
        return withStateLock {
            if let view = preparedView { return view.projection.records[_currentIndex].sync }
            guard !samples.isEmpty else {
                return AVSampleCursorSyncInfo(sampleIsFullSync: false, sampleIsPartialSync: false, sampleIsDroppable: false)
            }
            return samples[_currentIndex].readerSyncInfo
        }
    }

    var dependencyInfo: AVSampleCursorDependencyInfo {
        diagnostics?.record("getter")
        if let value = withStateLock({ preparedView.map { $0.projection.records[_currentIndex].dependency } }) { return value }
        let isKey = withStateLock {
            guard !samples.isEmpty else { return false }
            return samples[_currentIndex].keyframe
        }
        return AVSampleCursorDependencyInfo(
            sampleIndicatesWhetherItHasDependentSamples: false,
            sampleHasDependentSamples: false,
            sampleIndicatesWhetherItDependsOnOthers: true,
            sampleDependsOnOthers: ObjCBool(!isKey),
            sampleIndicatesWhetherItHasRedundantCoding: false,
            sampleHasRedundantCoding: false
        )
    }

    // MARK: - Navigation

    func stepInDecodeOrder(by count: Int64, completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        step(by: count, timeline: .decode, completionHandler: completionHandler)
    }

    func stepInPresentationOrder(by count: Int64, completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        step(by: count, timeline: .presentation, completionHandler: completionHandler)
    }

    private func stepWithinPublishedWindow(by count: Int64, timeline: MediaSampleCoverageTimeline,
                                          completionHandler: (Int64, (any Error)?) -> Void) -> Bool {
        if count == 0 { diagnostics?.record("localStep"); completionHandler(0, nil); return true }
        let move: (Int64, Int)? = withStateLock {
            guard let view = preparedView else { return nil }
            let position = timeline == .decode ? _currentIndex : view.analysis.presentationPositionByDecodeIndex[_currentIndex]
            guard let bounds = timeline == .decode ? view.decodeBounds : view.presentationBounds,
                  bounds.contains(position) else { return nil }
            let available = count > 0 ? bounds.upperBound - position : position - bounds.lowerBound
            let reachesBoundary = count > 0 ? view.snapshot.reachesTrackTail : view.snapshot.reachesTrackHead
            guard count.magnitude <= UInt64(available) || reachesBoundary else { return nil }
            let distance = Int(min(count.magnitude, UInt64(available)))
            let destination = position + (count > 0 ? distance : -distance)
            let index = timeline == .decode ? destination : view.analysis.presentationOrderDecodeIndices[destination]
            guard view.analysis.navigationEvidence.provesTraversal(from: _currentIndex, to: index) else { return nil }
            _currentIndex = index
            refreshLastKnownTimingLocked()
            return (count > 0 ? Int64(distance) : -Int64(distance), index)
        }
        guard let move else { return false }
        diagnostics?.record("localStep")
        recordSequentialMove(count: count, index: move.1)
        completionHandler(move.0, nil)
        return true
    }

    private func recordSequentialMove(count: Int64, index: Int) {
        guard count != 0, cursorSession != nil else { return }
        if count.magnitude > 8 { endSequentialObservation(); return }
        let sample = withStateLock { samples[index] }
        let direction: SeekContinuationDirection = count > 0 ? .forward : .backward
        let seconds = sample.dts ?? sample.pts
        let continuous = sequentialDirection == direction &&
            sequentialKey.map { direction == .forward ? sample.decodeOrderKey > $0 : sample.decodeOrderKey < $0 } == true &&
            sequentialSeconds.map { abs(seconds - $0) < 1 } == true
        if !continuous { endSequentialObservation() }
        sequentialStreak = continuous ? sequentialStreak + 1 : 1
        sequentialDirection = direction; sequentialKey = sample.decodeOrderKey; sequentialSeconds = seconds
        if sequentialStreak >= 2, lastSequentialReport.map({ abs(seconds - $0) >= 0.1 }) ?? true {
            lastSequentialReport = seconds
            submitSequentialObservation(offset: sample.offset, seconds: seconds, direction: direction)
        }
    }

    private func step(by count: Int64, timeline: MediaSampleCoverageTimeline, completionHandler: @escaping (Int64, (any Error)?) -> Void) {
        enqueueSerializedOperation(immediate: {
            self.stepWithinPublishedWindow(by: count, timeline: timeline, completionHandler: completionHandler)
        }) {
            do {
                self.diagnostics?.record("asyncStep")
                var state = self.captureCursorState()
                guard state.hasSamples else { throw MEError(.noSamples) }
                if let direct = try self.trackReader.directStep(from: state.samples[state.currentIndex].decodeOrderKey,
                                                                by: count, timeline: timeline) {
                    var destination = try self.state(from: direct.snapshot, currentIndex: 0)
                    guard let index = self.decodeIndexForSampleKey(direct.key, in: destination) else {
                        throw SeekError.internalFailure("Direct step window omits its destination")
                    }
                    destination.currentIndex = index
                    self.commitCursorState(destination)
                    self.recordSequentialMove(count: count, index: index)
                    completionHandler(direct.moved, nil)
                    return
                }
                var remaining = count
                var moved: Int64 = 0
                if count.magnitude > 8 {
                    self.sequentialStreak = 0; self.lastSequentialReport = nil
                    self.endSequentialObservation()
                }
                let operationID = self.trackReader.cursorHost?.diagnosticsMode == .minimal ? "" : UUID().uuidString
                let operationStart = MediaReaderLog.detailed ? Date() : nil
                var expansions = 0
                var stalledExpansions = 0
                while true {
                    let position = timeline == .decode ? state.currentIndex : state.presentationPositionByDecodeIndex[state.currentIndex]
                    let bounds = self.traversableBounds(in: state, timeline: timeline)
                    let boundary = count > 0 ? (bounds?.upperBound ?? position) : (bounds?.lowerBound ?? position)
                    let available = bounds?.contains(position) == true ? (count > 0 ? max(0, boundary - position) : max(0, position - boundary)) : 0
                    let distance = Int(min(remaining.magnitude, UInt64(available)))
                    let destination = count > 0 ? position + distance : position - distance
                    let decodeIndex = timeline == .decode ? destination : state.presentationOrderDecodeIndices[destination]
                    if self.isSuspiciousDecodeGap(from: state.currentIndex, to: decodeIndex, in: state) {
                        throw SeekError.decodeOrderConflict(trackIndex: self.trackReader.modelIndex, details: "Missing sample adjacency inside cursor traversal")
                    }
                    state.currentIndex = decodeIndex
                    let actual = count > 0 ? Int64(distance) : -Int64(distance)
                    moved += actual
                    remaining -= actual
                    if remaining == 0 || (bounds?.contains(position) == true && (count > 0 ? state.reachesTrackTail : state.reachesTrackHead)) {
                        self.commitCursorState(state)
                        self.recordSequentialMove(count: count, index: state.currentIndex)
                        let elapsed = operationStart.map { Date().timeIntervalSince($0) * 1000 } ?? 0
                        if expansions > 0 || elapsed > 20 {
                            if (self.trackReader.cursorHost?.diagnosticsMode ?? .defaultMode) == .detailed { MediaReaderLog.seek.info("cursor step completed cursor=\(self.cursorID, privacy: .public) operation=\(operationID, privacy: .public) count=\(count, privacy: .public) moved=\(moved, privacy: .public) expansions=\(expansions, privacy: .public) elapsedMs=\(elapsed, privacy: .public)") }
                        }
                        completionHandler(moved, nil)
                        return
                    }
                    try Task.checkCancellation()
                    guard stalledExpansions < self.expansionPolicy.maxAttempts else {
                        throw SeekError.internalFailure("Cursor continuation exhausted its metadata budget before reaching a proven boundary")
                    }
                    let key = state.samples[state.currentIndex].decodeOrderKey
                    let anchor = timeline == .decode ? state.decodeTimelineByDecodeIndex[state.currentIndex] : state.samples[state.currentIndex].pts
                    let refreshed = try await self.refreshedState(intent: ExpansionIntent(
                        timeline: timeline,
                        targetSeconds: anchor,
                        forceWindowReload: expansions > 0,
                        continuationDirection: count > 0 ? .forward : .backward,
                        operationID: operationID, remainingCount: remaining
                    ), from: state)
                    guard let index = self.decodeIndexForSampleKey(key, in: refreshed.state) else {
                        throw SeekError.decodeOrderConflict(trackIndex: self.trackReader.modelIndex, details: "Continuation lost the exact anchor sample")
                    }
                    stalledExpansions = refreshed.expanded ? 0 : stalledExpansions + 1
                    state = refreshed.state
                    state.currentIndex = index
                    expansions += 1
                    await Task.yield()
                }
            } catch {
                // A failed lookup is not EOF. Keep the committed position unchanged.
                completionHandler(0, error)
            }
        }
    }

    private func traversableBounds(in state: CursorState, timeline: MediaSampleCoverageTimeline) -> ClosedRange<Int>? {
        if let view = state.preparedView { return timeline == .decode ? view.decodeBounds : view.presentationBounds }
        return SeekOperationEvaluator.traversableBounds(count: state.sampleCount, timeline: timeline,
            reorderDepth: trackReader.hasNonTrivialFrameReordering ? max(0, trackReader.latestTrackModel.maxReorderFrames ?? 16) : 0,
            reachesHead: state.reachesTrackHead, reachesTail: state.reachesTrackTail)
    }

    func stepByDecodeTime(_ deltaDecodeTime: CMTime, completionHandler: @escaping (CMTime, Bool, (any Error)?) -> Void) {
        step(byTime: deltaDecodeTime, timeline: .decode, completionHandler: completionHandler)
    }

    func stepByPresentationTime(_ deltaPresentationTime: CMTime, completionHandler: @escaping (CMTime, Bool, (any Error)?) -> Void) {
        step(byTime: deltaPresentationTime, timeline: .presentation, completionHandler: completionHandler)
    }

    private func timeStepDestination(target: CMTime, forward: Bool, timeline: MediaSampleCoverageTimeline,
                                     in state: CursorState) -> (index: Int, pinned: Bool)? {
        guard let bounds = traversableBounds(in: state, timeline: timeline) else { return nil }
        func decodeIndex(at position: Int) -> Int {
            timeline == .decode ? position : state.presentationOrderDecodeIndices[position]
        }
        func quantizedTime(at position: Int) -> CMTime {
            let index = decodeIndex(at: position)
            if let view = state.preparedView {
                return timeline == .decode ? view.projection.records[index].dts : view.projection.records[index].pts
            }
            return timeline == .decode
                ? normalizedDecodeTimestamp(seconds: state.decodeTimelineByDecodeIndex[index], sampleIndex: index)
                : normalizedPresentationTimestamp(seconds: state.samples[index].pts, sampleIndex: index)
        }
        if CMTimeCompare(target, quantizedTime(at: bounds.lowerBound)) < 0 {
            return state.reachesTrackHead ? (decodeIndex(at: bounds.lowerBound), true) : nil
        }
        let upperTime = quantizedTime(at: bounds.upperBound)
        if CMTimeCompare(target, upperTime) > 0 {
            // Until the tail is proven, an unseen sample can change the floor.
            guard state.reachesTrackTail else { return nil }
            let index = decodeIndex(at: bounds.upperBound)
            let sample = state.samples[index]
            let duration: CMTime
            if timeline == .decode {
                duration = state.preparedView?.projection.records[index].duration ??
                    sample.readerDecodeDuration(from: upperTime) { sampleTime(seconds: $0, scale: timescale) }
            } else {
                duration = normalizedSampleDuration(seconds: sample.duration, sampleIndex: index)
            }
            return (index, CMTimeCompare(target, upperTime + duration) > 0)
        }
        var low = bounds.lowerBound
        var high = bounds.upperBound + 1
        while low < high {
            let mid = low + (high - low) / 2
            let cmp = CMTimeCompare(quantizedTime(at: mid), target)
            let before = forward ? cmp < 0 : cmp <= 0
            if before { low = mid + 1 } else { high = mid }
        }
        // Forward steps keep the first equal timestamp, backward steps the last; between timestamps both choose the floor.
        let position = forward && low <= bounds.upperBound && CMTimeCompare(quantizedTime(at: low), target) == 0 ? low : low - 1
        return (decodeIndex(at: position), false)
    }

    private func step(byTime delta: CMTime, timeline: MediaSampleCoverageTimeline, completionHandler: @escaping (CMTime, Bool, (any Error)?) -> Void) {
        enqueueSerializedOperation(immediate: {
            self.stepTimeWithinPublishedWindow(delta: delta, timeline: timeline, completionHandler: completionHandler)
        }) {
            do {
                self.endSequentialObservation()
                var state = self.captureCursorState()
                guard state.hasSamples else { throw MEError(.noSamples) }
                let initial = timeline == .decode ? self.decodeTimestamp(for: state) : self.presentationTimestamp(for: state)
                guard delta.isNumeric, delta.seconds.isFinite else { throw MEError(.invalidParameter) }
                if delta == .zero {
                    completionHandler(timeline == .decode ? self.decodeTimeStamp : self.presentationTimeStamp, false, nil)
                    return
                }
                let target = initial + delta
                guard target.seconds.isFinite else { throw MEError(.invalidParameter) }
                for attempt in 0...self.expansionPolicy.maxAttempts {
                    if let (index, pinned) = self.timeStepDestination(target: target, forward: delta.seconds >= 0,
                                                                     timeline: timeline, in: state) {
                        if self.isSuspiciousDecodeGap(from: state.currentIndex, to: index, in: state) {
                            throw SeekError.decodeOrderConflict(trackIndex: self.trackReader.modelIndex, details: "Time lookup crossed unresolved sample coverage")
                        }
                        state.currentIndex = index
                        self.commitCursorState(state)
                        completionHandler(timeline == .decode ? self.decodeTimeStamp : self.presentationTimeStamp, pinned, nil)
                        return
                    }
                    guard attempt < self.expansionPolicy.maxAttempts else {
                        throw SeekError.internalFailure("Time lookup exhausted metadata coverage")
                    }
                    state = try await self.refreshedState(intent: ExpansionIntent(
                        timeline: timeline, targetSeconds: target.seconds,
                        forceWindowReload: attempt > 0, continuationDirection: nil
                    ), from: state).state
                }
            } catch {
                completionHandler(timeline == .decode ? self.decodeTimeStamp : self.presentationTimeStamp, false, error)
            }
        }
    }

    func samplesWithEarlierDTSsMayHaveLaterPTSs(than cursor: any MESampleCursor) -> Bool {
        guard let other = cursor as? SampleCursor, other.trackReader === self.trackReader else {
            return false
        }
        let otherPTS = other.presentationTimeStamp.seconds
        return withStateLock {
            guard !samples.isEmpty else { return false }
            if !reachesTrackHead && _currentIndex < reorderSeamMargin && trackReader.hasNonTrivialFrameReordering { return true }
            guard _currentIndex > 0 else { return false }
            return prefixMaxPTS[_currentIndex - 1] > otherPTS
        }
    }

    func samplesWithLaterDTSsMayHaveEarlierPTSs(than cursor: any MESampleCursor) -> Bool {
        guard let other = cursor as? SampleCursor, other.trackReader === self.trackReader else {
            return false
        }
        let otherPTS = other.presentationTimeStamp.seconds
        return withStateLock {
            guard !samples.isEmpty else { return false }
            if !reachesTrackTail && _currentIndex + reorderSeamMargin >= samples.count && trackReader.hasNonTrivialFrameReordering { return true }
            guard _currentIndex < samples.count - 1 else { return false }
            return suffixMinPTS[_currentIndex + 1] < otherPTS
        }
    }

    private var reorderSeamMargin: Int {
        max(4, (trackReader.latestTrackModel.maxReorderFrames ?? 16) + 4)
    }

    // MARK: - Passive Data Delivery

    func sampleLocation() throws -> MESampleLocation {
        diagnostics?.record("location")
        if let (record, source) = withStateLock({ preparedView.map {
            ($0.projection.records[_currentIndex], $0.projection.byteSource)
        } }) {
            if record.customDelivery { throw MEError(.locationNotAvailable) }
            guard let range = record.storageRange, let source else {
                throw MEError(.internalFailure)
            }
            return MESampleLocation(byteSource: source, sampleLocation: range)
        }
        let (offset, size, byteSource, fileLength): (Int64, Int, MEByteSource, Int64) = try withStateLock {
            guard !samples.isEmpty else {
                throw MEError(.noSamples)
            }
            guard let reader = trackReader.cursorHost else {
                throw MEError(.internalFailure)
            }
            let frame = samples[_currentIndex]
            if frame.isInvisible || !(trackReader.latestTrackModel.strippedHeader?.isEmpty ?? true) ||
                (isOpus && (frame.trimStartNanoseconds != 0 || frame.trimEndNanoseconds != 0)) {
                throw MEError(.locationNotAvailable)
            }
            guard frame.offset >= 0, frame.size > 0 || (frame.size == 0 && frame.decodeOrdinal != nil) else {
                throw MEError(.invalidParameter)
            }
            return (frame.offset, frame.size, reader.byteSource, max(0, reader.sourceFileLength))
        }
        let length = Int64(size)
        let (endOffset, overflowed) = offset.addingReportingOverflow(length)
        guard !overflowed else {
            throw MEError(.invalidParameter)
        }
        guard endOffset <= fileLength else {
            throw MEError(.invalidParameter)
        }

        let range = AVSampleCursorStorageRange(offset: offset, length: length)

        return MESampleLocation(
            byteSource: byteSource,
            sampleLocation: range
        )
    }

    // Core Media stops byte-location audio reads once chunk details are offered (a failure sends it to sample
    // buffers, refused here).
    // Offer the method only where the track has chunks.
    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(chunkDetails) { return trackReader.providesChunkDetails }
        return super.responds(to: selector)
    }

    func chunkDetails() throws -> MESampleCursorChunk {
        let key: Int64? = withStateLock {
            guard !samples.isEmpty else { return nil }
            return samples[_currentIndex].decodeOrderKey
        }
        guard let key else { throw MEError(.noSamples) }
        guard let chunk = trackReader.chunkDetails(forSampleKey: key) else {
            throw MEError(.locationNotAvailable)
        }
        return chunk
    }

    // Restore stripped headers, mark invisible video and preserve Opus trims; ordinary packets keep Core
    // Media's byte-location path.
    // MediaExtension cannot convey ISO roll distance, so native Opus seek refresh is best effort (see
    // docs/reader-support.md).
    func loadSampleBufferContainingSamples(to endSampleCursor: (any MESampleCursor)?,
        completionHandler: @escaping (CMSampleBuffer?, (any Error)?) -> Void) {
        enqueueSerializedOperation {
            do {
                let header = self.trackReader.latestTrackModel.strippedHeader ?? Data()
                let state = self.captureCursorState()
                guard state.hasSamples else { throw MEError(.noSamples) }
                let first = state.samples[state.currentIndex]
                guard self.isOpus || !header.isEmpty || first.isInvisible else { throw MEError(.locationNotAvailable) }
                guard let reader = self.trackReader.cursorHost,
                      let format = self.currentSampleFormatDescription else { throw MEError(.internalFailure) }
                let end: MKVSampleModel
                if let cursor = endSampleCursor {
                    guard let cursor = cursor as? SampleCursor, cursor.trackReader === self.trackReader else {
                        throw MEError(.invalidParameter)
                    }
                    let endState = cursor.captureCursorState()
                    guard endState.hasSamples else { throw MEError(.noSamples) }
                    end = endState.samples[endState.currentIndex]
                } else { end = first }
                guard end.decodeOrderKey >= first.decodeOrderKey else { throw MEError(.noSamples) }
                var packets = [first]
                if end.decodeOrderKey != first.decodeOrderKey {
                    let walk = self.copy() as! SampleCursor
                    while packets.last!.decodeOrderKey != end.decodeOrderKey {
                        let moved = try await walk.deliveryStep(by: 1)
                        guard moved == 1 else { throw MEError(.noSamples) }
                        let next = walk.captureCursorState()
                        let sample = next.samples[next.currentIndex]
                        guard sample.decodeOrderKey <= end.decodeOrderKey else { throw MEError(.invalidParameter) }
                        packets.append(sample)
                    }
                }
                let restored = try await MKVAudioSampleBufferBuilder.readPackets(
                    packets, restoring: header, fileLength: reader.sourceFileLength
                ) { offset, size in
                    try await withCheckedThrowingContinuation { continuation in
                        reader.byteSource.read(length: size, from: offset) { bytes, error in
                            if let error { continuation.resume(throwing: error) }
                            else if let bytes { continuation.resume(returning: bytes) }
                            else { continuation.resume(throwing: MEError(.internalFailure)) }
                        }
                    }
                }
                let buffer: CMSampleBuffer
                if self.isOpus {
                    buffer = try MKVAudioSampleBufferBuilder.makeOpusBuffer(
                        packets: restored.packets, data: restored.data, format: format)
                } else {
                    buffer = try MKVAudioSampleBufferBuilder.makeCompressedBuffer(
                        packets: restored.packets, data: restored.data, format: format, timescale: self.timescale)
                }
                completionHandler(buffer, nil)
            } catch { completionHandler(nil, error) }
        }
    }

    private func deliveryStep(by count: Int64) async throws -> Int64 {
        try await withCheckedThrowingContinuation { continuation in
            stepInDecodeOrder(by: count) { moved, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: moved) }
            }
        }
    }

    // MARK: - NSCopying

    func copy(with zone: NSZone? = nil) -> Any {
        diagnostics?.record("copy")
        let (snapshot, startIndex, sharedView): (MediaCursorCacheSnapshot, Int, PreparedCursorView?) = withStateLock {
            (
                snapshot,
                _currentIndex,
                preparedView
            )
        }
        let copiedSession: (any SampleCursorSession)? = trackReader.makeCursorSession() ?? cursorSession
        let copy = SampleCursor(
            trackReader: self.trackReader,
            startIndex: startIndex,
            cursorSession: copiedSession,
            initialCache: snapshot,
            preparedView: sharedView
        )
        return copy
    }
}

typealias MKVSampleCursor = SampleCursor
